// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.20;

import "./RoeRegistry.sol";

/**
 * @title  RoeCommandLog — PoC2 command ledger for the force-protection advance.
 * @notice Mirrors PoC1's CommandLog (Pattern B): the Verifier settles the verdict
 *         (RoeRegistry.neutralisedCount), but the commander (ship D) EXPLICITLY
 *         orders the protected asset to resume via advance(). Machine verifies;
 *         human commands. The on-chain gate is neutralisedCount(procedureId) > 0.
 *
 * commander is immutable — no rotation path (fail-closed): lost/compromised key
 * ⇒ redeploy the suite.
 */
contract RoeCommandLog {
    RoeRegistry public immutable registry;   // for the neutralised gate
    address     public immutable commander;  // ship D's command key (advance authority)

    struct AdvanceRecord {
        uint256 procedureId;   // UNDER WHAT verification — the neutralised procedure
        uint256 speed;         // WHAT was ordered — the asset's advance speed
        uint256 blockNumber;   // WHEN — L1 block height (replay-defence context)
        uint256 timestamp;     // WHEN — wall-clock
        address commander;     // WHO — the authority that issued the order
    }
    AdvanceRecord[] public advances;

    /// @notice THE final output: the threat is cleared and the asset is ordered to
    ///         advance. Relay ships watch for this; blockNumber is the replay context.
    event AssetAdvance(
        uint256 indexed blockNumber,
        uint256 indexed procedureId,
        uint256         speed,
        address         commander
    );

    modifier onlyCommander() {
        require(msg.sender == commander, "RoeCommandLog: onlyCommander");
        _;
    }

    constructor(address registryAddr, address commanderAddress) {
        require(registryAddr     != address(0), "RoeCommandLog: registry = 0x0");
        require(commanderAddress != address(0), "RoeCommandLog: commander = 0x0");
        registry  = RoeRegistry(registryAddr);
        commander = commanderAddress;
    }

    /// @notice Record the asset advance. Reverts unless the caller is the commander
    ///         AND the procedure has at least one STARK-verified neutralised threat.
    /// @param speed opaque speed value carried in the event (100 = full ahead; any non-zero ok).
    function advance(uint256 procedureId, uint256 speed) external onlyCommander {
        require(speed > 0, "RoeCommandLog: speed must be > 0");
        require(
            registry.neutralisedCount(procedureId) > 0,
            "RoeCommandLog: threat not neutralised"
        );
        advances.push(AdvanceRecord({
            procedureId: procedureId,
            speed:       speed,
            blockNumber: block.number,
            timestamp:   block.timestamp,
            commander:   msg.sender
        }));
        emit AssetAdvance(block.number, procedureId, speed, msg.sender);
    }

    function advanceCount() external view returns (uint256) { return advances.length; }
    function getAdvance(uint256 idx) external view returns (AdvanceRecord memory) {
        require(idx < advances.length, "RoeCommandLog: invalid idx");
        return advances[idx];
    }
}