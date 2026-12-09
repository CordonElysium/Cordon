// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {AggregatorV3Interface} from "../interfaces/AggregatorV3Interface.sol";
import {IERC8056} from "../interfaces/IERC8056.sol";
import {l1ToL2Alias} from "./MirrorXStock.sol";

/// Elysium side of one xStock price: a Chainlink-style feed (rounds 1, 2, ...) filled by
/// ElysiumRelay with the HyperCore oracle price of the matching perp, USD per share. The
/// Cordon PriceOracle multiplies it by the MirrorXStock multiplier, as it does for
/// Robinhood Stock Tokens, and applies its own heartbeat and round checks.
contract MirrorFeed is AggregatorV3Interface {
    struct Round {
        int192 answer;
        uint64 updatedAt;
    }

    /// Oldest observation a ticket may carry when it lands (normal delivery is about a minute).
    uint256 public constant MAX_DELAY = 5 minutes;

    address public immutable relay; // the aliased ElysiumRelay
    IERC8056 public immutable stock; // the MirrorXStock this feed prices
    uint80 public latestRound;
    uint256 public lastObservedAt;
    mapping(uint80 => Round) internal rounds;

    /// Emitted for every new round.
    event Pushed(uint80 indexed roundId, int256 answer, uint256 updatedAt);

    error NotRelay();
    error BadAnswer();

    /// `relayOnHyperEVM` is the ElysiumRelay address on the parent chain (not aliased).
    constructor(address relayOnHyperEVM, IERC8056 stock_) {
        (relay, stock) = (l1ToL2Alias(relayOnHyperEVM), stock_);
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    /// Adds a round for a price observed on HyperEVM at `observedAt`. The round is stamped
    /// with this block's time, when it is published here, so a round never appears after
    /// the fact in PriceOracle's history. A ticket older than MAX_DELAY, or older than one
    /// already applied, is ignored: nobody can hold tickets back and pick a past price. So
    /// is a price observed before the stock's last multiplier change once that change is
    /// in force: it would be stamped after the change and paired with the new multiplier.
    function push(int256 answer, uint256 observedAt) external {
        if (msg.sender != relay) revert NotRelay();
        if (answer <= 0 || answer > type(int192).max) revert BadAnswer();
        if (observedAt <= lastObservedAt || observedAt + MAX_DELAY < block.timestamp) return;
        uint256 actionAt = stock.effectiveAt();
        if (observedAt < actionAt && actionAt <= block.timestamp) return;
        lastObservedAt = observedAt;
        uint80 id = ++latestRound;
        rounds[id] = Round(int192(answer), uint64(block.timestamp));
        emit Pushed(id, answer, block.timestamp);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return getRoundData(latestRound);
    }

    /// An unknown round reads as zeros, which PriceOracle rejects as stale.
    function getRoundData(uint80 id) public view returns (uint80, int256, uint256, uint256, uint80) {
        Round memory r = rounds[id];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}
