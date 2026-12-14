// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console} from "forge-std-1.11.0/Script.sol";

/// @dev Minimal interface shared by `TLRankedAuction` and `TLRankedAuction1155`.
interface IRankedAuction {
    struct BidView {
        uint32 bidId;
        address bidder;
        uint128 amount;
        uint32 next;
        uint32 prev;
        uint32 rank;
        bool claimed;
    }

    function openAt() external view returns (uint64);
    function duration() external view returns (uint64);
    function state() external view returns (uint8);
    function listSize() external view returns (uint32);
    function nextRank() external view returns (uint32);
    function nextUnallocatedRank() external view returns (uint32);
    function pendingProceeds() external view returns (uint256);
    function NUM_TOKENS() external view returns (uint32);

    function startSettlingAuction() external;
    function processRanks(uint32 numToProcess) external;
    function claim(uint32 bidId) external;
    function withdrawLeftOverPrizeTokens(address tokenRecipient, uint256 numToProcess) external;
    function withdrawPendingProceeds(uint256 amount, address payoutAddress) external;

    function getBids(uint32 startBidId, uint32 limit) external view returns (BidView[] memory bids, uint32 numReturned);
}

/// @title SettleAuctions
/// @notice Drives one or more ranked auctions (ERC-721 or ERC-1155 variant) through settlement.
///         Every step reads onchain state first, so the script is idempotent: re-running it
///         picks up wherever a previous run left off and skips auctions that aren't ready.
///
///         Entry points (pass with `--sig`):
///           run(address[])                          start settling + process ranks + claim every bid
///           settle(address[])                       start settling + process ranks only
///           claimAll(address[])                     claim every unclaimed bid on settled auctions
///           ownerWithdraw(address[],address,address) owner only: leftover prize tokens + pending proceeds
///                                                   (reverts in simulation if the sender isn't the owner)
contract SettleAuctions is Script {
    uint8 internal constant CONFIGURING = 0;
    uint8 internal constant LIVE = 1;
    uint8 internal constant SETTLING = 2;
    uint8 internal constant SETTLED = 3;

    /// @dev Ranks processed per `processRanks` tx. ~8k gas per rank, so 256 stays well under block limits.
    uint32 internal constant RANK_BATCH = 256;
    /// @dev Page size for reading bids.
    uint32 internal constant PAGE_SIZE = 100;

    /////////////////////////////////////////////////////////////////////
    // Entry points
    /////////////////////////////////////////////////////////////////////

    function run(address[] calldata auctions) external {
        vm.startBroadcast();
        for (uint256 i = 0; i < auctions.length; ++i) {
            IRankedAuction auction = IRankedAuction(auctions[i]);
            _logHeader(auction);
            _settle(auction);
            _claimAll(auction);
        }
        vm.stopBroadcast();
    }

    function settle(address[] calldata auctions) external {
        vm.startBroadcast();
        for (uint256 i = 0; i < auctions.length; ++i) {
            IRankedAuction auction = IRankedAuction(auctions[i]);
            _logHeader(auction);
            _settle(auction);
        }
        vm.stopBroadcast();
    }

    function claimAll(address[] calldata auctions) external {
        vm.startBroadcast();
        for (uint256 i = 0; i < auctions.length; ++i) {
            IRankedAuction auction = IRankedAuction(auctions[i]);
            _logHeader(auction);
            _claimAll(auction);
        }
        vm.stopBroadcast();
    }

    function ownerWithdraw(address[] calldata auctions, address tokenRecipient, address payoutAddress) external {
        vm.startBroadcast();
        for (uint256 i = 0; i < auctions.length; ++i) {
            IRankedAuction auction = IRankedAuction(auctions[i]);
            _logHeader(auction);
            _ownerWithdraw(auction, tokenRecipient, payoutAddress);
        }
        vm.stopBroadcast();
    }

    /////////////////////////////////////////////////////////////////////
    // Steps
    /////////////////////////////////////////////////////////////////////

    function _settle(IRankedAuction auction) internal {
        uint8 state = auction.state();

        if (state == CONFIGURING) {
            console.log("  skip: auction is still CONFIGURING");
            return;
        }

        if (state == LIVE) {
            uint256 endTime = uint256(auction.openAt()) + uint256(auction.duration());
            if (block.timestamp <= endTime) {
                console.log("  skip: auction has not ended, ends at", endTime);
                return;
            }
            console.log("  startSettlingAuction()");
            auction.startSettlingAuction();
            state = auction.state();
        }

        while (state == SETTLING) {
            uint32 remaining = auction.listSize() - (auction.nextRank() - 1);
            uint32 batch = remaining > RANK_BATCH ? RANK_BATCH : remaining;
            console.log("  processRanks(%s), %s remaining", batch, remaining);
            auction.processRanks(batch);
            state = auction.state();
        }

        console.log("  auction is SETTLED");
    }

    function _claimAll(IRankedAuction auction) internal {
        if (auction.state() != SETTLED) {
            console.log("  skip claims: auction is not SETTLED");
            return;
        }

        uint256 claimed;
        uint256 alreadyClaimed;
        uint32 cursor = 0; // 0 starts at head
        while (true) {
            (IRankedAuction.BidView[] memory bids, uint32 numReturned) = auction.getBids(cursor, PAGE_SIZE);
            for (uint256 i = 0; i < numReturned; ++i) {
                IRankedAuction.BidView memory bid = bids[i];
                if (bid.claimed) {
                    ++alreadyClaimed;
                    continue;
                }
                auction.claim(bid.bidId);
                ++claimed;
            }
            if (numReturned < PAGE_SIZE || bids[numReturned - 1].next == 0) break;
            cursor = bids[numReturned - 1].next;
        }

        console.log("  claimed %s bids (%s already claimed)", claimed, alreadyClaimed);
    }

    function _ownerWithdraw(IRankedAuction auction, address tokenRecipient, address payoutAddress) internal {
        if (auction.state() != SETTLED) {
            console.log("  skip: auction is not SETTLED");
            return;
        }

        uint32 numTokens = auction.NUM_TOKENS();
        uint32 leftover = numTokens - (auction.nextUnallocatedRank() - 1);
        if (auction.listSize() < numTokens && leftover > 0) {
            console.log("  withdrawLeftOverPrizeTokens(%s), to", leftover, tokenRecipient);
            auction.withdrawLeftOverPrizeTokens(tokenRecipient, leftover);
        } else {
            console.log("  no leftover prize tokens");
        }

        uint256 proceeds = auction.pendingProceeds();
        if (proceeds > 0) {
            console.log("  withdrawPendingProceeds(%s wei), to", proceeds, payoutAddress);
            auction.withdrawPendingProceeds(proceeds, payoutAddress);
        } else {
            console.log("  no pending proceeds");
        }
    }

    /////////////////////////////////////////////////////////////////////
    // Helpers
    /////////////////////////////////////////////////////////////////////

    function _logHeader(IRankedAuction auction) internal view {
        console.log("");
        console.log("Auction", address(auction));
        console.log("  state:", _stateName(auction.state()));
    }

    function _stateName(uint8 state) internal pure returns (string memory) {
        if (state == CONFIGURING) return "CONFIGURING";
        if (state == LIVE) return "LIVE";
        if (state == SETTLING) return "SETTLING";
        return "SETTLED";
    }
}
