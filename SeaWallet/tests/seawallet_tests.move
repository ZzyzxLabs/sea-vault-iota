module SeaWallet::seawallet_tests;
use sui::test_scenario;
use sui::test_utils;
use sui::coin;
use std::string;
use std::vector;

const ALICE: address = @0xA;
const BOB: address = @0xB;
const CAROL: address = @0xC;

// Helper: create a fresh String for table/dynamic-field keys each time
fun s(name: &vector<u8>): string::String { string::utf8(copy *name) }

const NAME_SUI: vector<u8> = b"SUI";
const NAME_NFT: vector<u8> = b"NFT-ABC";

// 1) Create a vault, add members, ensure total percentage = 100, then tweak member config
#[test]
fun t_create_and_members_and_check_percentage() {
    let alice = @0xA;
    let bob   = @0xB;
    let carol = @0xC;

    let mut sc = test_scenario::begin(alice);

    // Tx #1: create a vault (Vault becomes shared; OwnerCap is sent to alice)
    create_vault(sc.ctx());

    // Pull out OwnerCap and the shared Vault
    let mut owner = sc.take_from_sender<OwnerCap>();
    let mut vault = sc.take_shared<SeaVault>();

    // Add two members by addresses (bob 60%, carol 40%)
    let mut addrs = vector::empty<address>();
    vector::push_back(&mut addrs, bob);
    vector::push_back(&mut addrs, carol);

    let mut pcts = vector::empty<u8>();
    vector::push_back(&mut pcts, 60);
    vector::push_back(&mut pcts, 40);

    add_member_by_addresses(&owner, &mut vault, addrs, pcts, sc.ctx());

    // Ensure total percentage equals 100
    check_percentage(&owner, &mut vault);

    // Temporarily change member (capID=1) to 30% and deactivate; (would break 100 if kept)
    modify_member_cap(&owner, &mut vault, 1, 30, false);

    // Restore to 40% and activate to keep later tests independent
    modify_member_cap(&owner, &mut vault, 1, 40, true);
    check_percentage(&owner, &mut vault);

    // Return objects to scenario storage
    sc.return_to_sender(owner);
    sc.return_shared(vault);
    sc.end();
}

// 2) Deposit IOTA, organize (merge), owner takes a partial amount, then reclaim the rest
#[test]
fun t_deposit_organize_take_reclaim_sui() {
    let alice = @0xA;

    let mut sc = test_scenario::begin(alice);
    create_vault(sc.ctx());

    let mut owner = sc.take_from_sender<OwnerCap>();
    let mut vault = sc.take_shared<SeaVault>();

    // Mint test SUI and deposit (1000)
    let c1 = coin::mint_for_testing<SUI>(1000, sc.ctx());
    add_coin<SUI>(&owner, &mut vault, s(&NAME_SUI), c1);

    // Mint 500 more and organize (merge) into the vault's coin
    let c2 = coin::mint_for_testing<SUI>(500, sc.ctx());
    organize_coin<SUI>(&owner, &mut vault, s(&NAME_SUI), c2);

    // Owner takes 200 out
    take_coin<SUI>(&owner, &mut vault, s(&NAME_SUI), 200, sc.ctx());

    // Now asset_sum["SUI"] should be 1300
    let left = *table::borrow(&vault.asset_sum, s(&NAME_SUI));
    assert!(left == 1300, 0);

    // Reclaim the entire remaining SUI (transfer back to owner)
    reclaim_asset<Coin<SUI>>(&owner, &mut vault, s(&NAME_SUI), sc.ctx());

    sc.return_to_sender(owner);
    sc.return_shared(vault);
    sc.end();
}

// 3) member_withdraw: first triggers grace period, then actually distributes on second call
#[test]
fun t_member_withdraw_two_phase() {
    let alice = @0xA;
    let bob   = @0xB;

    let mut sc = test_scenario::begin(alice);
    create_vault(sc.ctx());

    let mut owner = sc.take_from_sender<OwnerCap>();
    let mut vault = sc.take_shared<SeaVault>();

    // Add a single member for bob with 100%
    let mut addrs = vector::empty<address>();
    vector::push_back(&mut addrs, bob);

    let mut pcts = vector::empty<u8>();
    vector::push_back(&mut pcts, 100);

    add_member_by_addresses(&owner, &mut vault, addrs, pcts, sc.ctx());

    // Switch to bob to later withdraw
    sc.return_to_sender(owner);
    sc.return_shared(vault);
    sc.next_tx(bob);

    // Switch back to alice to deposit funds into the vault
    sc.next_tx(alice);
    let mut owner2 = sc.take_from_sender<OwnerCap>();
    let mut vault2 = sc.take_shared<SeaVault>();

    // Deposit 1000 SUI
    let c = coin::mint_for_testing<SUI>(1000, sc.ctx());
    add_coin<SUI>(&owner2, &mut vault2, s(&NAME_SUI), c);

    // Force "time passed" by rewinding timestamps to make withdraw precondition true
    vault2.last_update = 0;
    vault2.time_left = 0;

    sc.return_to_sender(owner2);
    sc.return_shared(vault2);

    // Back to bob: take MemberCap and the shared Vault + shared Clock
    sc.next_tx(bob);
    let mut mcap = sc.take_from_sender<MemberCap>();
    let mut v = sc.take_shared<SeaVault>();
    let clock = sc.take_shared<Clock>();

    // First call: should only enter grace_period (sets is_warned = true), no transfer yet
    member_withdraw<SUI>(&mut mcap, &mut v, &clock, s(&NAME_SUI), sc.ctx());
    assert!(v.is_warned, 0);

    // Rewind again to satisfy the time condition for the second call
    v.last_update = 0;
    v.time_left = 0;

    // Second call: transfer 100% share to bob; withdrawn_count increments
    member_withdraw<SUI>(&mut mcap, &mut v, &clock, s(&NAME_SUI), sc.ctx());
    assert!(mcap.withdrawn_count == 1, 0);

    // Clean up
    sc.return_shared(clock);
    sc.return_to_sender(mcap);
    sc.return_shared(v);
    sc.end();
}

// 4) Taking more than available should abort with ENotEnough
#[test, expected_failure(abort_code = ENotEnough)]
fun t_take_coin_not_enough_should_abort() {
    let alice = @0xA;
    let mut sc = test_scenario::begin(alice);
    create_vault(sc.ctx());

    let mut owner = sc.take_from_sender<OwnerCap>();
    let mut vault = sc.take_shared<SeaVault>();

    let c = coin::mint_for_testing<SUI>(100, sc.ctx());
    add_coin<SUI>(&owner, &mut vault, s(&NAME_SUI), c);

    // Attempt to take 1000 (greater than 100) -> ENotEnough
    take_coin<SUI>(&owner, &mut vault, s(&NAME_SUI), 1000, sc.ctx());
}

// 5) Using a mismatched OwnerCap against another vault should abort with ENotYourVault
#[test, expected_failure(abort_code = ENotYourVault)]
fun t_wrong_vault_id_should_abort() {
    let alice = @0xA;
    let mut sc = test_scenario::begin(alice);

    // Create two vaults
    create_vault(sc.ctx());
    create_vault(sc.ctx());

    // Take two OwnerCaps from sender
    let owner1 = sc.take_from_sender<OwnerCap>();
    let owner2 = sc.take_from_sender<OwnerCap>();

    // Take the (latest) shared vault from scenario
    let mut v = sc.take_shared<SeaVault>();

    // Use owner1 to modify owner2's vault -> ENotYourVault
    modify_member_cap(&owner1, &mut v, 0, 100, true);
}

// 6) publish: write a marker to dynamic field and verify it exists
#[test]
fun t_publish_marker() {
    let alice = @0xA;
    let mut sc = test_scenario::begin(alice);
    create_vault(sc.ctx());

    let owner = sc.take_from_sender<OwnerCap>();
    let mut v = sc.take_shared<SeaVault>();

    let blob = string::utf8(b"BLOB-ID-001");
    publish(&mut v, &owner, blob);

    // Verify the dynamic field exists
    let ok = df::exists<string::String, u64>(&v.id, string::utf8(b"BLOB-ID-001"));
    assert!(ok, 0);

    sc.return_to_sender(owner);
    sc.return_shared(v);
    sc.end();
}

