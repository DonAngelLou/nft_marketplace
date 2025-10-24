// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// NFT Marketplace with minting, listing, and purchase functionality
module don::don_marketplace {
    use sui::url::{Self, Url};
    use std::string;
    use sui::coin;
    use sui::sui::SUI;
    use sui::balance::{Self, Balance};

    /// An NFT that can be minted, listed, and traded
    public struct DevNetNFT has key, store {
        id: UID,
        /// Name for the token
        name: string::String,
        /// Description of the token
        description: string::String,
        /// URL for the token image
        url: Url,
    }

    /// A listing resource that holds an NFT for sale
    /// NOTE: This Listing *contains* the NFT object to make transfers atomic and avoid
    /// transferring the NFT to an address derived from the listing UID (which can orphan it).
    public struct Listing has key {
        id: UID,
        /// The NFT being sold — stored directly in the listing
        nft: DevNetNFT,
        /// Price in MIST (1 SUI = 1,000,000,000 MIST)
        price: u64,
        /// The seller's address
        seller: address,
    }

    /// Shared marketplace object to track all listings and fees
    public struct Marketplace has key {
        id: UID,
        /// Owner/admin address with permission to withdraw fees
        owner: address,
        /// Balance to hold marketplace fees
        balance: Balance<SUI>,
    }

    // ===== Events =====

    public struct MintNFTEvent has copy, drop {
        object_id: ID,
        creator: address,
        name: string::String,
    }

    public struct ListNFTEvent has copy, drop {
        listing_id: ID,
        nft_id: ID,
        seller: address,
        price: u64,
    }

    public struct DelistNFTEvent has copy, drop {
        listing_id: ID,
        nft_id: ID,
    }

    public struct PurchaseNFTEvent has copy, drop {
        listing_id: ID,
        nft_id: ID,
        buyer: address,
        seller: address,
        price: u64,
    }

    // ===== Errors =====

    const EInvalidPrice: u64 = 0;
    const EInsufficientPayment: u64 = 1;
    const ENotSeller: u64 = 2;
    const EUnauthorized: u64 = 3;

    // ===== Initialization =====

    /// Initialize the marketplace (call once during deployment)
    /// Sets the sender as the marketplace owner/admin.
    fun init(ctx: &mut TxContext) {
        let owner = tx_context::sender(ctx);
        let marketplace = Marketplace {
            id: object::new(ctx),
            owner,
            balance: balance::zero(),
        };
        transfer::share_object(marketplace);
    }

    // ===== Entry Functions for External Interaction =====

    /// Mint a new NFT and transfer to sender (entry function for wallet/IDE interaction)
    entry fun mint_to_sender(
        name: vector<u8>,
        description: vector<u8>,
        url: vector<u8>,
        ctx: &mut TxContext
    ) {
        let sender = tx_context::sender(ctx);
        let nft = DevNetNFT {
            id: object::new(ctx),
            name: string::utf8(name),
            description: string::utf8(description),
            // NOTE: using unsafe constructor as original — consider validation in production
            url: url::new_unsafe_from_bytes(url)
        };

        sui::event::emit(MintNFTEvent {
            object_id: object::uid_to_inner(&nft.id),
            creator: sender,
            name: nft.name,
        });

        transfer::public_transfer(nft, sender);
    }

    /// Update NFT description (entry function)
    entry fun update_nft_description(
        nft: &mut DevNetNFT,
        new_description: vector<u8>,
    ) {
        nft.description = string::utf8(new_description)
    }

    /// Burn an NFT (entry function)
    entry fun burn_nft(nft: DevNetNFT) {
        let DevNetNFT { id, name: _, description: _, url: _ } = nft;
        object::delete(id)
    }

    /// List an NFT for sale (entry function). The NFT is moved into the Listing resource.
    entry fun list_nft_for_sale(
        nft: DevNetNFT,
        price: u64,
        ctx: &mut TxContext
    ) {
        assert!(price > 0, EInvalidPrice);

        let seller = tx_context::sender(ctx);

        let listing = Listing {
            id: object::new(ctx),
            nft, // moved into listing
            price,
            seller,
        };

        let listing_id = object::id(&listing);
        let nft_id = object::id(&listing.nft);

        sui::event::emit(ListNFTEvent {
            listing_id,
            nft_id,
            seller,
            price,
        });

        // Share the listing so anyone can purchase it
        transfer::share_object(listing);
    }

    /// Purchase a listed NFT (entry function)
    /// This function now transfers the NFT to the buyer atomically.
    entry fun buy_nft(
        listing: Listing,
        mut payment: coin::Coin<SUI>,
        marketplace: &mut Marketplace,
        ctx: &mut TxContext
    ) {
        let Listing {
            id,
            nft,
            price,
            seller,
        } = listing;

        let payment_value = coin::value(&payment);
        assert!(payment_value >= price, EInsufficientPayment);

        let buyer = tx_context::sender(ctx);

        // Get NFT ID before transferring
        let nft_id = object::id(&nft);

        // Calculate marketplace fee (2% fee)
        let fee_amount = price * 2 / 100;
        let seller_amount = price - fee_amount;

        // Split payment
        let fee_coin = coin::split(&mut payment, fee_amount, ctx);
        let seller_coin = coin::split(&mut payment, seller_amount, ctx);

        // Add fee to marketplace balance
        balance::join(&mut marketplace.balance, coin::into_balance(fee_coin));

        // Transfer payment to seller
        transfer::public_transfer(seller_coin, seller);

        // Transfer NFT to buyer — crucial fix to avoid orphaning the NFT
        transfer::public_transfer(nft, buyer);

        // Return excess payment to buyer
        if (coin::value(&payment) > 0) {
            transfer::public_transfer(payment, buyer);
        } else {
            coin::destroy_zero(payment);
        };

        sui::event::emit(PurchaseNFTEvent {
            listing_id: object::uid_to_inner(&id),
            nft_id,
            buyer,
            seller,
            price,
        });

        // Explicitly delete the listing UID
        object::delete(id);
    }

    /// Delist an NFT (entry function) — returns the NFT to the seller
    entry fun cancel_listing(
        listing: Listing,
        ctx: &TxContext
    ) {
        let sender = tx_context::sender(ctx);
        assert!(sender == listing.seller, ENotSeller);

        let Listing {
            id,
            nft,
            price: _,
            seller,
        } = listing;

        // Get NFT ID before transferring
        let nft_id = object::id(&nft);

        // Transfer the nft back to seller
        transfer::public_transfer(nft, seller);

        sui::event::emit(DelistNFTEvent {
            listing_id: object::uid_to_inner(&id),
            nft_id,
        });

        object::delete(id);
    }

    // ===== Public Functions for Composability =====

    /// Mint a new NFT and return it (composable pattern)
    public fun mint(
        name: vector<u8>,
        description: vector<u8>,
        url: vector<u8>,
        ctx: &mut TxContext
    ): DevNetNFT {
        DevNetNFT {
            id: object::new(ctx),
            name: string::utf8(name),
            description: string::utf8(description),
            url: url::new_unsafe_from_bytes(url)
        }
    }

    /// Update the description of an NFT
    public fun update_description(
        nft: &mut DevNetNFT,
        new_description: vector<u8>,
    ) {
        nft.description = string::utf8(new_description)
    }

    /// Burn an NFT permanently
    public fun burn(nft: DevNetNFT) {
        let DevNetNFT { id, name: _, description: _, url: _ } = nft;
        object::delete(id)
    }

    /// List an NFT for sale at a specified price (composable)
    public fun list_nft(
        nft: DevNetNFT,
        price: u64,
        ctx: &mut TxContext
    ) {
        assert!(price > 0, EInvalidPrice);

        let seller = tx_context::sender(ctx);

        let listing = Listing {
            id: object::new(ctx),
            nft,
            price,
            seller,
        };

        let listing_id = object::id(&listing);
        let nft_id = object::id(&listing.nft);

        sui::event::emit(ListNFTEvent {
            listing_id,
            nft_id,
            seller,
            price,
        });

        transfer::share_object(listing);
    }

    /// Purchase a listed NFT - returns excess payment if any (composable)
    #[allow(lint(self_transfer))]
    public fun purchase_nft(
        listing: Listing,
        mut payment: coin::Coin<SUI>,
        marketplace: &mut Marketplace,
        ctx: &mut TxContext
    ): option::Option<coin::Coin<SUI>> {
        let Listing {
            id: listing_id,
            nft,
            price,
            seller,
        } = listing;

        let payment_value = coin::value(&payment);
        assert!(payment_value >= price, EInsufficientPayment);

        let buyer = tx_context::sender(ctx);

        let fee_amount = price * 2 / 100;
        let seller_amount = price - fee_amount;

        let fee_coin = coin::split(&mut payment, fee_amount, ctx);
        let seller_coin = coin::split(&mut payment, seller_amount, ctx);

        balance::join(&mut marketplace.balance, coin::into_balance(fee_coin));
        transfer::public_transfer(seller_coin, seller);

        let nft_id = object::id(&nft);
        
        // Transfer the NFT to buyer
        transfer::public_transfer(nft, buyer);

        sui::event::emit(PurchaseNFTEvent {
            listing_id: object::uid_to_inner(&listing_id),
            nft_id,
            buyer,
            seller,
            price,
        });

        object::delete(listing_id);

        if (coin::value(&payment) > 0) {
            option::some(payment)
        } else {
            coin::destroy_zero(payment);
            option::none()
        }
    }

    /// Delist an NFT (composable) — returns NFT to seller
    public fun delist_nft(
        listing: Listing,
        ctx: &TxContext
    ) {
        let sender = tx_context::sender(ctx);
        assert!(sender == listing.seller, ENotSeller);

        let Listing {
            id: listing_id,
            nft,
            price: _,
            seller,
        } = listing;

        let nft_id = object::id(&nft);

        transfer::public_transfer(nft, seller);

        sui::event::emit(DelistNFTEvent {
            listing_id: object::uid_to_inner(&listing_id),
            nft_id,
        });

        object::delete(listing_id);
    }

    // ===== Getter Functions (View Functions) =====

    /// Get the NFT's name
    public fun name(nft: &DevNetNFT): &string::String {
        &nft.name
    }

    /// Get the NFT's description
    public fun description(nft: &DevNetNFT): &string::String {
        &nft.description
    }

    /// Get the NFT's URL
    public fun url(nft: &DevNetNFT): &Url {
        &nft.url
    }

    /// Get the NFT's ID
    public fun nft_id(nft: &DevNetNFT): ID {
        object::id(nft)
    }

    /// Get listing price
    public fun listing_price(listing: &Listing): u64 {
        listing.price
    }

    /// Get listing seller
    public fun listing_seller(listing: &Listing): address {
        listing.seller
    }

    /// Get listing NFT ID
    public fun listing_nft_id(listing: &Listing): ID {
        object::id(&listing.nft)
    }

    /// Get listing ID
    public fun listing_id(listing: &Listing): ID {
        object::id(listing)
    }

    /// Get marketplace balance
    public fun marketplace_balance(marketplace: &Marketplace): u64 {
        balance::value(&marketplace.balance)
    }

    // ===== Admin Functions =====

    /// Withdraw marketplace fees — only owner can withdraw
    entry fun withdraw_marketplace_fees(
        marketplace: &mut Marketplace,
        amount: u64,
        recipient: address,
        ctx: &mut TxContext
    ) {
        let caller = tx_context::sender(ctx);
        assert!(caller == marketplace.owner, EUnauthorized);
        let withdrawn = coin::take(&mut marketplace.balance, amount, ctx);
        transfer::public_transfer(withdrawn, recipient);
    }

    // ===== Test Helper Functions =====

    #[test_only]
    /// Create and share a marketplace for testing purposes
    public fun test_init(ctx: &mut TxContext) {
        let marketplace = Marketplace {
            id: object::new(ctx),
            owner: tx_context::sender(ctx),
            balance: balance::zero(),
        };
        transfer::share_object(marketplace);
    }
}


#[test_only]
module don::don_marketplace_tests {
    use don::don_marketplace::{Self, DevNetNFT, Marketplace, Listing};
    use sui::test_scenario::{Self as ts};
    use sui::coin;
    use sui::sui::SUI;

    #[test]
    fun test_mint_list_buy_and_withdraw() {
        let seller = @0xA;
        let buyer = @0xB;
        let admin = @0xC;

        let mut scenario = ts::begin(admin);

        // Create and share marketplace
        ts::next_tx(&mut scenario, admin);
        {
            don_marketplace::test_init(ts::ctx(&mut scenario));
        };
        
        // Mint NFT and transfer to seller
        ts::next_tx(&mut scenario, seller);
        {
            let nft = don_marketplace::mint(
                b"Test NFT",
                b"A test NFT",
                b"https://example.com/nft.png",
                ts::ctx(&mut scenario)
            );
            transfer::public_transfer(nft, seller);
        };

        // Seller lists NFT
        ts::next_tx(&mut scenario, seller);
        {
            let nft = ts::take_from_sender<DevNetNFT>(&scenario);
            don_marketplace::list_nft_for_sale(nft, 1000, ts::ctx(&mut scenario));
        };

        // Buyer purchases NFT
        ts::next_tx(&mut scenario, buyer);
        {
            let mut marketplace = ts::take_shared<Marketplace>(&scenario);
            let listing = ts::take_shared<Listing>(&scenario);
            
            // Create payment coin with sufficient amount
            let payment = coin::mint_for_testing<SUI>(1000, ts::ctx(&mut scenario));
            
            don_marketplace::buy_nft(listing, payment, &mut marketplace, ts::ctx(&mut scenario));
            
            ts::return_shared(marketplace);
        };

        // Verify buyer received the NFT
        ts::next_tx(&mut scenario, buyer);
        {
            assert!(ts::has_most_recent_for_sender<DevNetNFT>(&scenario), 0);
        };

        // Admin withdraws fees
        ts::next_tx(&mut scenario, admin);
        {
            let mut marketplace = ts::take_shared<Marketplace>(&scenario);
            let balance = don_marketplace::marketplace_balance(&marketplace);
            
            // Should have collected 2% fee (20 from 1000)
            assert!(balance == 20, 1);
            
            don_marketplace::withdraw_marketplace_fees(&mut marketplace, 20, admin, ts::ctx(&mut scenario));
            
            ts::return_shared(marketplace);
        };

        ts::end(scenario);
    }

    #[test]
    fun test_cancel_listing() {
        let seller = @0xA;

        let mut scenario = ts::begin(seller);

        // Mint NFT
        ts::next_tx(&mut scenario, seller);
        {
            let nft = don_marketplace::mint(
                b"Test NFT",
                b"A test NFT",
                b"https://example.com/nft.png",
                ts::ctx(&mut scenario)
            );
            transfer::public_transfer(nft, seller);
        };

        // List NFT
        ts::next_tx(&mut scenario, seller);
        {
            let nft = ts::take_from_sender<DevNetNFT>(&scenario);
            don_marketplace::list_nft_for_sale(nft, 1000, ts::ctx(&mut scenario));
        };

        // Cancel listing
        ts::next_tx(&mut scenario, seller);
        {
            let listing = ts::take_shared<Listing>(&scenario);
            don_marketplace::cancel_listing(listing, ts::ctx(&mut scenario));
        };

        // Verify seller got NFT back
        ts::next_tx(&mut scenario, seller);
        {
            assert!(ts::has_most_recent_for_sender<DevNetNFT>(&scenario), 0);
            let nft = ts::take_from_sender<DevNetNFT>(&scenario);
            ts::return_to_sender(&scenario, nft);
        };

        ts::end(scenario);
    }

    #[test]
    fun test_update_and_burn_nft() {
        let owner = @0xA;

        let mut scenario = ts::begin(owner);

        // Mint NFT
        ts::next_tx(&mut scenario, owner);
        {
            let nft = don_marketplace::mint(
                b"Test NFT",
                b"Original description",
                b"https://example.com/nft.png",
                ts::ctx(&mut scenario)
            );
            transfer::public_transfer(nft, owner);
        };

        // Update description
        ts::next_tx(&mut scenario, owner);
        {
            let mut nft = ts::take_from_sender<DevNetNFT>(&scenario);
            don_marketplace::update_description(&mut nft, b"Updated description");
            ts::return_to_sender(&scenario, nft);
        };

        // Burn NFT
        ts::next_tx(&mut scenario, owner);
        {
            let nft = ts::take_from_sender<DevNetNFT>(&scenario);
            don_marketplace::burn(nft);
        };

        ts::end(scenario);
    }
}