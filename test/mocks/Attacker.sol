// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniAMM} from "../../src/MiniAMM.sol";

/// @notice When it receives the callback token from the pool, it tries to swap again inside the same call
///         (i.e. while the first swap has not finished). Records whether the nested call reverted.
contract Attacker {
    MiniAMM public immutable pool;
    IERC20 public immutable tokenA;
    IERC20 public immutable tokenB;
    bool public attacking;
    bool public reentryReverted;
    bytes public reentryError;

    constructor(MiniAMM _pool) {
        pool = _pool;
        tokenA = _pool.tokenA();
        tokenB = _pool.tokenB();
        tokenA.approve(address(_pool), type(uint256).max);
        tokenB.approve(address(_pool), type(uint256).max);
    }

    function attack(uint256 amountIn) external {
        attacking = true;
        pool.swap(tokenB, amountIn, 0, address(this)); // receive tokenA (callback token) -> hook fires
        attacking = false;
    }

    function onTokenReceived(address, uint256) external {
        if (!attacking) return;
        attacking = false; // only one nested attempt
        try pool.swap(tokenB, 1000, 0, address(this)) {
            reentryReverted = false;
        } catch (bytes memory err) {
            reentryReverted = true;
            reentryError = err;
        }
    }
}
