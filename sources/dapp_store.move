module dapp_store::usage_tracker {

    use sui::clock::Clock;
    use sui::table::{Table, add, new, contains, borrow, borrow_mut};
    use sui::vec_map::{VecMap, empty, contains as vec_contains, get, get_mut, insert};
    use sui::event;
    use sui::object::{UID, ID, new as object_new, uid_to_inner};
    use sui::tx_context::{TxContext, sender};
    use sui::transfer;

    // ==================== Error Codes ====================
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_DAPP_NOT_FOUND: u64 = 2;
    const E_INVALID_RATING: u64 = 3;
    const E_ALREADY_REVIEWED: u64 = 4;
    const E_NO_USAGE_DATA: u64 = 5;

    // ==================== Structs ====================

    public struct DAppRepository has key {
        id: UID,
        dapps: Table<ID, DAppData>,
        admin: address,
        total_dapps: u64,
    }

    public struct DAppData has store {
        name: vector<u8>,
        description: vector<u8>,
        developer: address,
        url: vector<u8>,
        total_connections: u64,
        unique_users: u64,
        total_reviews: u64,
        average_rating: u64, // scaled by 1000
        created_at: u64,
    }

    public struct ConnectionTracker has key {
        id: UID,
        user: address,
        usage_data: VecMap<ID, UsageStats>,
    }

    public struct UsageStats has store, copy, drop {
        dapp_id: ID,
        connect_count: u64,
        last_connected: u64,
        first_connected: u64,
        total_time_spent: u64, // in seconds
    }

    public struct Review has key, store {
        id: UID,
        user: address,
        dapp_id: ID,
        rating: u8, // 1-5
        comment: vector<u8>,
        usage_score: u64,
        weighted_rating: u64,
        timestamp: u64,
    }

    public struct DeveloperCap has key, store {
        id: UID,
        dapp_id: ID,
        developer: address,
    }

    // ==================== Events ====================

    public struct DAppRegisteredEvent has copy, drop {
        dapp_id: ID,
        name: vector<u8>,
        developer: address,
        timestamp: u64,
    }

    public struct WalletConnectedEvent has copy, drop {
        user: address,
        dapp_id: ID,
        connect_count: u64,
        timestamp: u64,
    }

    public struct ReviewSubmittedEvent has copy, drop {
        review_id: ID,
        user: address,
        dapp_id: ID,
        rating: u8,
        usage_score: u64,
        weighted_rating: u64,
    }

    public struct UsageCheckedEvent has copy, drop {
        user: address,
        dapp_id: ID,
        usage_score: u64,
    }

    // ==================== Init ====================

    public fun init(ctx: &mut TxContext) {
        let repository = DAppRepository {
            id: object_new(ctx),
            dapps: new(ctx),
            admin: sender(ctx),
            total_dapps: 0,
        };
        transfer::share_object(repository);
    }

    // ==================== Repository Functions ====================

    public fun register_dapp(
        repository: &mut DAppRepository,
        name: vector<u8>,
        description: vector<u8>,
        url: vector<u8>,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        let developer = sender(ctx);
        let dapp_uid = object_new(ctx);
        let dapp_id = uid_to_inner(&dapp_uid);
        let timestamp = clock::timestamp_ms(clock);

        let dapp_data = DAppData {
            name,
            description,
            developer,
            url,
            total_connections: 0,
            unique_users: 0,
            total_reviews: 0,
            average_rating: 0,
            created_at: timestamp,
        };

        add(&mut repository.dapps, copy dapp_id, dapp_data);
        repository.total_dapps = repository.total_dapps + 1;

        let dev_cap = DeveloperCap {
            id: dapp_uid,
            dapp_id: copy dapp_id,
            developer,
        };

        transfer::transfer(dev_cap, developer);

        event::emit(DAppRegisteredEvent {
            dapp_id: copy dapp_id,
            name,
            developer,
            timestamp,
        });
    }

    // ==================== Client Side - Connection Tracking ====================

    public fun create_connection_tracker(ctx: &mut TxContext) {
        let tracker = ConnectionTracker {
            id: object_new(ctx),
            user: sender(ctx),
            usage_data: empty(),
        };

        transfer::transfer(tracker, sender(ctx));
    }

    public fun connect_to_dapp(
        repository: &mut DAppRepository,
        tracker: &mut ConnectionTracker,
        dapp_id: ID,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        let user = sender(ctx);
        assert!(contains(&repository.dapps, copy dapp_id), E_DAPP_NOT_FOUND);

        let timestamp = clock::timestamp_ms(clock);

        if (vec_contains(&tracker.usage_data, &dapp_id)) {
            let usage_stats = get_mut(&mut tracker.usage_data, &dapp_id);
            usage_stats.connect_count = usage_stats.connect_count + 1;
            usage_stats.last_connected = timestamp;
        } else {
            let new_stats = UsageStats {
                dapp_id: copy dapp_id,
                connect_count: 1,
                last_connected: timestamp,
                first_connected: timestamp,
                total_time_spent: 0,
            };
            insert(&mut tracker.usage_data, copy dapp_id, new_stats);

            let dapp_data = borrow_mut(&mut repository.dapps, copy dapp_id);
            dapp_data.unique_users = dapp_data.unique_users + 1;
        };

        let dapp_data = borrow_mut(&mut repository.dapps, copy dapp_id);
        dapp_data.total_connections = dapp_data.total_connections + 1;

        let usage = get(&tracker.usage_data, &dapp_id);

        event::emit(WalletConnectedEvent {
            user,
            dapp_id: copy dapp_id,
            connect_count: usage.connect_count,
            timestamp,
        });
    }

    public fun update_usage_time(
        tracker: &mut ConnectionTracker,
        dapp_id: ID,
        time_spent_seconds: u64,
        _ctx: &mut TxContext
    ) {
        assert!(vec_contains(&tracker.usage_data, &dapp_id), E_NO_USAGE_DATA);

        let usage_stats = get_mut(&mut tracker.usage_data, &dapp_id);
        usage_stats.total_time_spent = usage_stats.total_time_spent + time_spent_seconds;
    }

    // ==================== Check Usage ====================

    fun calculate_usage_score(usage: &UsageStats): u64 {
        let connections = usage.connect_count;
        let minutes = usage.total_time_spent / 3600;

        let base_score = (connections * 2) + (hours * 5);

        if (connections > 100) {
            base_score + 50
        } else if (connections > 50) {
            base_score + 25
        } else if (connections > 20) {
            base_score + 10
        } else {
            base_score
        }
    }

    public fun check_usage(
        tracker: &ConnectionTracker,
        dapp_id: ID,
    ): u64 {
        if (!vec_contains(&tracker.usage_data, &dapp_id)) {
            return 0
        };
        let usage = get(&tracker.usage_data, &dapp_id);
        calculate_usage_score(usage)
    }

    public fun emit_usage_check(
        tracker: &ConnectionTracker,
        dapp_id: ID,
        ctx: &mut TxContext
    ) {
        let user = sender(ctx);
        let usage_score = check_usage(tracker, copy dapp_id);

        event::emit(UsageCheckedEvent {
            user,
            dapp_id: copy dapp_id,
            usage_score,
        });
    }

    // ==================== View Review & Connect ====================

    fun calculate_weighted_rating(rating: u8, usage_score: u64): u64 {
        let base = (rating as u64) * 1000;

        let multiplier = if (usage_score > 100) {
            3000
        } else {
            1000 + (usage_score * 20)
        };

        (base * multiplier) / 1000
    }

    public fun submit_review(
        repository: &mut DAppRepository,
        tracker: &ConnectionTracker,
        dapp_id: ID,
        rating: u8,
        comment: vector<u8>,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        let user = sender(ctx);

        assert!(contains(&repository.dapps, copy dapp_id), E_DAPP_NOT_FOUND);
        assert!(rating >= 1 && rating <= 5, E_INVALID_RATING);
        assert!(vec_contains(&tracker.usage_data, &dapp_id), E_NO_USAGE_DATA);

        let usage = get(&tracker.usage_data, &dapp_id);
        let usage_score = calculate_usage_score(usage);
        let weighted_rating = calculate_weighted_rating(rating, usage_score);

        let review_uid = object_new(ctx);
        let review_id = uid_to_inner(&review_uid);

        let review = Review {
            id: review_uid,
            user,
            dapp_id: copy dapp_id,
            rating,
            comment,
            usage_score,
            weighted_rating,
            timestamp: clock::timestamp_ms(clock),
        };

        let dapp_data = borrow_mut(&mut repository.dapps, copy dapp_id);
        let total = dapp_data.total_reviews;
        let current_avg = dapp_data.average_rating;

        let new_avg = if (total == 0) {
            weighted_rating
        } else {
            ((current_avg * total) + weighted_rating) / (total + 1)
        };

        dapp_data.total_reviews = total + 1;
        dapp_data.average_rating = new_avg;

        event::emit(ReviewSubmittedEvent {
            review_id,
            user,
            dapp_id: copy dapp_id,
            rating,
            usage_score,
            weighted_rating,
        });

        transfer::share_object(review);
    }

    // ==================== View Functions ====================

    public fun get_total_connections(repository: &DAppRepository, dapp_id: ID): u64 {
        if (!contains(&repository.dapps, copy dapp_id)) {
            return 0
        };
        borrow(&repository.dapps, copy dapp_id).total_connections
    }

    public fun get_unique_users(repository: &DAppRepository, dapp_id: ID): u64 {
        if (!contains(&repository.dapps, copy dapp_id)) {
            return 0
        };
        borrow(&repository.dapps, copy dapp_id).unique_users
    }

    public fun get_average_rating(repository: &DAppRepository, dapp_id: ID): u64 {
        if (!contains(&repository.dapps, copy dapp_id)) {
            return 0
        };
        borrow(&repository.dapps, copy dapp_id).average_rating
    }

    public fun get_user_connections(tracker: &ConnectionTracker, dapp_id: ID): u64 {
        if (!vec_contains(&tracker.usage_data, &dapp_id)) {
            return 0
        };
        get(&tracker.usage_data, &dapp_id).connect_count
    }
}
