import '../../../../core/bloc/safe_cubit.dart';
import '../../../../core/constants/app_strings.dart';
import '../../../../core/network/api_exception.dart';
import '../../../../core/utils/app_logger.dart';
import '../../../clients/data/clients_repository.dart';
import '../../../clients/data/models/child_org.dart';
import '../../../clients/data/models/client.dart';
import '../../../clients/data/models/client_address.dart';
import '../../../clients/data/models/client_status.dart';
import '../../../clients/data/models/clients_query.dart';
import '../../../clients/data/models/paginated_clients.dart';
import '../../../clients/data/models/sales_person_option.dart';
import '../../../clients/data/models/transport_agency.dart';
import '../../data/models/cart_line.dart';
import '../../data/products_repository.dart';
import 'checkout_state.dart';

class CheckoutCubit extends SafeCubit<CheckoutState> {
  final ClientsRepository _clientsRepository;
  final ProductsRepository _productsRepository;

  CheckoutCubit({
    required ClientsRepository clientsRepository,
    required ProductsRepository productsRepository,
    bool isAdmin = false,
  }) : _clientsRepository = clientsRepository,
       _productsRepository = productsRepository,
       super(CheckoutState(isAdmin: isAdmin));

  /// The picker shows every client the sales person can order for, so one
  /// generous page beats paging through a dropdown.
  static const int CLIENT_PAGE_SIZE = 30;

  Future<void> loadClients() async {
    emit(state.copyWith(status: CheckoutStatus.loading, clearError: true));

    if (state.isAdmin) await _loadSalesPersons();

    await _fetchClients();
  }

  Future<void> _loadSalesPersons() async {
    emit(state.copyWith(isLoadingSalesPersons: true));
    try {
      final List<SalesPersonOption> options = await _clientsRepository
          .fetchSalesPersons();
      emit(state.copyWith(salesPersons: options, isLoadingSalesPersons: false));
    } catch (e) {
      AppLogger.session('failed to load sales persons for admin booking: $e');
      emit(state.copyWith(isLoadingSalesPersons: false));
    }
  }

  Future<void> _fetchClients() async {
    try {
      final PaginatedClients result = await _clientsRepository.fetchClients(
        page: 1,
        pageSize: CLIENT_PAGE_SIZE,
        query: const ClientsQuery().withSelection(_STATUS_FILTER, {
          ClientStatusX.VERIFIED,
        }),
        rangeParamsByKey: const {},
        salesPersonId: state.bookingFor?.id,
        all: true,
      );

      emit(
        state.copyWith(status: CheckoutStatus.ready, clients: result.results),
      );
    } on ApiException catch (e) {
      _emitFailure(e.message);
    } catch (e) {
      AppLogger.session('failed to load clients for checkout: $e');
      _emitFailure(AppStrings.SOMETHING_WENT_WRONG);
    }
  }

  static const String _STATUS_FILTER = 'status';

  /// Switches whose clients the picker shows. Clearing the choice (``null``)
  /// goes back to booking as the admin themselves. Any client/address/agency
  /// already chosen belonged to the old scope, so it is dropped.
  Future<void> selectSalesPerson(SalesPersonOption? person) async {
    if (state.bookingFor?.id == person?.id) return;

    emit(
      state.copyWith(
        bookingFor: person,
        clearBookingFor: person == null,
        status: CheckoutStatus.loading,
        clients: const [],
        addresses: const [],
        agencies: const [],
        clearClient: true,
        clearAddress: true,
        clearAgency: true,
        clearValidation: true,
        clearError: true,
      ),
    );

    await _fetchClients();
  }

  /// Picking a client replaces the address and agency options. Both are link
  /// ids scoped to that client and absent from the list payload, so they come
  /// from their own picker endpoints.
  Future<void> selectClient(Client client) async {
    if (state.client?.publicId == client.publicId) return;

    emit(
      state.copyWith(
        client: client,
        addresses: const [],
        agencies: const [],
        isLoadingLinks: true,
        clearAddress: true,
        clearAgency: true,
        clearValidation: true,
        clearError: true,
        // A "Delivery To" place is scoped to the previous client, same as
        // the address/agency options it sits next to.
        deliversElsewhere: false,
        deliveryPlaces: const [],
        clearDeliveryPlace: true,
        isAddingNewDeliveryPlace: false,
        newDeliveryPlace: const NewDeliveryPlaceDraft(),
        clearDeliveryPlaceError: true,
      ),
    );

    try {
      final List<ClientAddress> addresses = await _clientsRepository
          .fetchAddresses(client.publicId, salesPersonId: state.bookingFor?.id);
      final List<TransportAgency> agencies = await _clientsRepository
          .fetchTransportAgencies(
            client.publicId,
            salesPersonId: state.bookingFor?.id,
          );

      if (state.client?.publicId != client.publicId) return;

      final ClientAddress? address = _primaryOf<ClientAddress>(
        addresses,
        (item) => item.isPrimary,
      );

      final List<TransportAgency> options = _buildAgencyOptions(
        agencies,
        deliveryPlaces: state.deliveryPlaces,
        selectedPlace: state.deliveryPlace,
      );

      emit(
        state.copyWith(
          addresses: addresses,
          agencies: options,
          isLoadingLinks: false,
          address: address,
          clearAddress: address == null,
          agency: _defaultAgency(options, selectedPlace: state.deliveryPlace),
        ),
      );
    } on ApiException catch (e) {
      if (state.client?.publicId != client.publicId) return;
      emit(state.copyWith(isLoadingLinks: false, errorMessage: e.message));
    } catch (e) {
      AppLogger.session('failed to load delivery options: $e');
      if (state.client?.publicId != client.publicId) return;
      emit(
        state.copyWith(
          isLoadingLinks: false,
          errorMessage: AppStrings.SOMETHING_WENT_WRONG,
        ),
      );
    }
  }

  void selectAddress(ClientAddress address) =>
      emit(state.copyWith(address: address, clearValidation: true));

  void selectAgency(TransportAgency agency) =>
      emit(state.copyWith(agency: agency));

  void clearAgency() => emit(state.copyWith(clearAgency: true));

  /// Turns the "Deliver to a different place" section on or off. Turning it
  /// on for the first time fetches the client's existing places; turning it
  /// off drops anything picked or half-filled, so switching it back on
  /// starts clean.
  Future<void> setDeliversElsewhere(bool value) async {
    if (state.deliversElsewhere == value) return;

    final List<TransportAgency> options = _buildAgencyOptions(
      state.agencies,
      deliveryPlaces: state.deliveryPlaces,
      selectedPlace: null,
    );
    emit(
      state.copyWith(
        deliversElsewhere: value,
        clearDeliveryPlace: true,
        isAddingNewDeliveryPlace: false,
        newDeliveryPlace: const NewDeliveryPlaceDraft(),
        clearDeliveryPlaceError: true,
        clearValidation: true,
        agencies: options,
        agency: _defaultAgency(options, selectedPlace: null),
      ),
    );

    if (value && state.deliveryPlaces.isEmpty && state.client != null) {
      await _loadDeliveryPlaces();
    }
  }

  Future<void> _loadDeliveryPlaces() async {
    final Client? client = state.client;
    if (client == null) return;

    emit(state.copyWith(isLoadingDeliveryPlaces: true));
    try {
      final List<ChildOrg> places = await _clientsRepository.fetchChildOrgs(
        client.publicId,
        salesPersonId: state.bookingFor?.id,
      );
      if (state.client?.publicId != client.publicId) return;
      final List<TransportAgency> options = _buildAgencyOptions(
        state.agencies,
        deliveryPlaces: places,
        selectedPlace: state.deliveryPlace,
      );
      emit(
        state.copyWith(
          deliveryPlaces: places,
          isLoadingDeliveryPlaces: false,
          agencies: options,
          agency: _defaultAgency(options, selectedPlace: state.deliveryPlace),
        ),
      );
    } catch (e) {
      AppLogger.session('failed to load delivery places: $e');
      if (state.client?.publicId != client.publicId) return;
      emit(state.copyWith(isLoadingDeliveryPlaces: false));
    }
  }

  void selectDeliveryPlace(ChildOrg place) {
    final List<TransportAgency> options = _buildAgencyOptions(
      state.agencies,
      deliveryPlaces: state.deliveryPlaces,
      selectedPlace: place,
    );
    emit(
      state.copyWith(
        deliveryPlace: place,
        isAddingNewDeliveryPlace: false,
        clearDeliveryPlaceError: true,
        clearValidation: true,
        agencies: options,
        agency: _defaultAgency(options, selectedPlace: place),
      ),
    );
  }

  /// Opens the inline "add a new delivery place" form instead of picking an
  /// existing one.
  void startNewDeliveryPlace() {
    final List<TransportAgency> options = _buildAgencyOptions(
      state.agencies,
      deliveryPlaces: state.deliveryPlaces,
      selectedPlace: null,
    );
    emit(
      state.copyWith(
        isAddingNewDeliveryPlace: true,
        clearDeliveryPlace: true,
        clearDeliveryPlaceError: true,
        clearValidation: true,
        agencies: options,
        agency: _defaultAgency(options, selectedPlace: null),
      ),
    );
  }

  void updateNewDeliveryPlace(NewDeliveryPlaceDraft draft) =>
      emit(state.copyWith(newDeliveryPlace: draft, clearValidation: true));

  /// Leaves the "add a new one" form to pick from the client's existing
  /// delivery places instead -- the other direction from
  /// [startNewDeliveryPlace], without touching [deliversElsewhere] itself.
  void useExistingDeliveryPlace() {
    final List<TransportAgency> options = _buildAgencyOptions(
      state.agencies,
      deliveryPlaces: state.deliveryPlaces,
      selectedPlace: null,
    );
    emit(
      state.copyWith(
        isAddingNewDeliveryPlace: false,
        newDeliveryPlace: const NewDeliveryPlaceDraft(),
        clearDeliveryPlaceError: true,
        clearValidation: true,
        agencies: options,
        agency: _defaultAgency(options, selectedPlace: null),
      ),
    );
  }

  void updateComments(String value) => emit(state.copyWith(comments: value));

  void goToDelivery() => emit(state.copyWith(step: CheckoutStep.delivery));

  void backToReview() => emit(state.copyWith(step: CheckoutStep.review));

  Future<bool> placeOrder(List<CartLine> lines) async {
    final Client? client = state.client;
    final ClientAddress? address = state.address;

    if (client == null) {
      emit(
        state.copyWith(
          validationMessage: AppStrings.VALIDATION_CLIENT_REQUIRED,
        ),
      );
      return false;
    }
    if (address == null || address.id == 0) {
      emit(
        state.copyWith(
          validationMessage: AppStrings.VALIDATION_ADDRESS_REQUIRED,
        ),
      );
      return false;
    }
    if (state.deliversElsewhere) {
      if (!state.isAddingNewDeliveryPlace && state.deliveryPlace == null) {
        emit(
          state.copyWith(
            validationMessage: AppStrings.VALIDATION_DELIVERY_PLACE_REQUIRED,
          ),
        );
        return false;
      }
      if (state.isAddingNewDeliveryPlace &&
          !state.newDeliveryPlace.isComplete) {
        emit(
          state.copyWith(
            validationMessage:
                AppStrings.VALIDATION_DELIVERY_PLACE_INCOMPLETE,
          ),
        );
        return false;
      }
    }
    if (lines.isEmpty) return false;

    emit(state.copyWith(isSubmitting: true, clearError: true));

    try {
      await _productsRepository.createOrder(
        clientPublicId: client.publicId,
        clientAddressId: address.id,
        // Zero means no real agency link id (private dispatch or an unmatched
        // child-place transport name) so the key is dropped.
        clientTransportAgencyId:
            (state.agency == null || state.agency!.id == 0)
            ? null
            : state.agency!.id,
        specialComments: state.comments,
        lines: lines,
        createdBy: state.bookingFor?.id,
        bookedFor: _bookedForPayload(),
      );

      emit(state.copyWith(isSubmitting: false));
      return true;
    } on ApiException catch (e) {
      emit(state.copyWith(isSubmitting: false, errorMessage: e.message));
      return false;
    } catch (e) {
      AppLogger.session('failed to place order: $e');
      emit(
        state.copyWith(
          isSubmitting: false,
          errorMessage: AppStrings.SOMETHING_WENT_WRONG,
        ),
      );
      return false;
    }
  }

  /// The `booked_for` request body: null when delivering to the client as
  /// normal, `{"id": ...}` for a picked existing place (never resending its
  /// other fields, which the backend would then insist still match exactly),
  /// or the full creation object for a brand-new one.
  Map<String, dynamic>? _bookedForPayload() {
    if (!state.deliversElsewhere) return null;

    final ChildOrg? picked = state.deliveryPlace;
    if (picked != null) return {'id': picked.id};

    final NewDeliveryPlaceDraft draft = state.newDeliveryPlace;
    if (!draft.isComplete) return null;

    return {
      'party_name': draft.partyName.trim(),
      'village_name': draft.villageName.trim(),
      'address': {
        'line_1': draft.line1.trim(),
        'line_2': draft.line2.trim(),
        'district': draft.district.trim(),
        'pincode': draft.pincode.trim(),
        'city': draft.city!.id,
        'state': draft.state!.id,
        'country': draft.country!.id,
        'delivery_to': draft.deliveryTo.trim(),
      },
      if (draft.transportName.trim().isNotEmpty)
        'transport_name': draft.transportName.trim(),
      if (draft.contactNumber.trim().isNotEmpty)
        'contact_number': draft.contactNumber.trim(),
    };
  }

  static T? _primaryOf<T>(List<T> items, bool Function(T) isPrimary) {
    if (items.isEmpty) return null;
    for (final T item in items) {
      if (isPrimary(item)) return item;
    }
    return items.first;
  }

  static List<TransportAgency> _buildAgencyOptions(
    List<TransportAgency> baseOptions, {
    required List<ChildOrg> deliveryPlaces,
    ChildOrg? selectedPlace,
  }) {
    final List<TransportAgency> parentAgencies = baseOptions
        .where((agency) => agency.id != 0)
        .toList();
    final List<TransportAgency> options = [TransportAgency.PRIVATE_DISPATCH];
    final Set<String> seen = {};
    final Map<String, TransportAgency> byName = {
      for (final TransportAgency agency in parentAgencies)
        agency.name.trim().toLowerCase(): agency,
    };

    void addAgency(TransportAgency agency) {
      final String name = agency.name.trim();
      if (name.isEmpty) return;
      final String key = name.toLowerCase();
      if (!seen.add(key)) return;
      options.add(
        TransportAgency(id: agency.id, name: name, isPrimary: agency.isPrimary),
      );
    }

    for (final TransportAgency agency in parentAgencies) {
      addAgency(agency);
    }

    for (final ChildOrg place in deliveryPlaces) {
      final String name = place.transportName.trim();
      if (name.isEmpty) continue;
      final TransportAgency? match = byName[name.toLowerCase()];
      addAgency(match ?? TransportAgency(name: name));
    }

    // Ensure selected place's transport is selectable even if not in list.
    if (selectedPlace != null) {
      final String name = selectedPlace.transportName.trim();
      if (name.isNotEmpty) {
        final TransportAgency? match = byName[name.toLowerCase()];
        addAgency(match ?? TransportAgency(name: name));
      }
    }

    return options;
  }

  static TransportAgency _defaultAgency(
    List<TransportAgency> options, {
    ChildOrg? selectedPlace,
  }) {
    if (selectedPlace != null) {
      final String wanted = selectedPlace.transportName.trim().toLowerCase();
      if (wanted.isNotEmpty) {
        for (final TransportAgency option in options) {
          if (option.name.trim().toLowerCase() == wanted) return option;
        }
      }
    }
    return TransportAgency.PRIVATE_DISPATCH;
  }

  void _emitFailure(String message) {
    final String trimmed = message.trim();
    emit(
      state.copyWith(
        status: CheckoutStatus.failure,
        errorMessage: trimmed.isEmpty
            ? AppStrings.SOMETHING_WENT_WRONG
            : trimmed,
      ),
    );
  }
}
