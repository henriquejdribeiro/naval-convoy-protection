// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";

interface IStarknetMessaging {
    function sendMessageToL2(uint256 toAddress, uint256 selector, uint256[] calldata payload)
        external payable returns (bytes32 msgHash, uint256 nonce);
}

/**
 * @title  RoeRegistry — PoC2 force-protection PROCEDURE registry.
 * @notice A *procedure* is a reproducible Rules-of-Engagement action. The coalition
 *         can open one for any protected asset / place, as many as needed, with NO
 *         time limit. A single procedure neutralises VARIOUS threats over its life:
 *         every settled kill chain (detect→classify→engage→assess) records another
 *         neutralisation. Neutralisation storage is written only by the bound
 *         RoeVerifier once a STARK settles.
 */
contract RoeRegistry is Ownable {
    uint8 public constant N_NODES = 4;   // detector, leader, interceptor, missile

    // Value = starknet_keccak("open_mission") — the L2 roe_protocol handler name.
    // (When the L2 handler is renamed to open_procedure, set this to
    //  starknet_keccak("open_procedure").)
    uint256 public constant OPEN_PROCEDURE_SELECTOR =
        0x01381a5270fc622706a5aab78c38befa97ad661a0b93c5ca016ad2581862b2df;

    struct RoeSpec {
        uint32 assetX;        // E7 protected-asset (coalition 3) position
        uint32 assetY;
        uint32 exclRadius;    // E7 exclusion / engagement envelope
        uint32 detRadius;     // E7 detector sensing range
        uint32 closingMin;    // closing-speed threshold (knots·100)
        uint8  iffRequired;   // 1 = IFF mandatory
        uint8  nNodes;        // 4
        uint8  minTracks;     // detector reports before classification (2)
        uint32 interceptTol;  // E7 BDA tolerance
    }                         // NO timeWindow — a procedure has no time limit.

    // ── anchors ──────────────────────────────────────────────────────────
    address public immutable commander;            // only caller allowed to openProcedure()
    IStarknetMessaging public immutable core;      // the swarm's L1→L2 StarkWare core

    address public verifier;                        // bound RoeVerifier (neutralisation writer)
    uint256 public roeProtocolL2;                   // L2 roe_protocol address (dispatch destination)

    mapping(uint256 => RoeSpec)   public specs;             // procedureId → RoE order
    mapping(uint256 => uint256)   public neutralisedCount;  // procedureId → threats neutralised
    mapping(uint256 => bytes32[]) internal _neutralisedChainHashes;

    event ProcedureOpened(uint256 indexed procedureId, RoeSpec spec);
    event ThreatNeutralised(uint256 indexed procedureId, uint256 indexed index, bytes32 swarmHash);
    event VerifierUpdated(address indexed previous, address indexed current);

    modifier onlyCommander() { require(msg.sender == commander, "RoeRegistry: onlyCommander"); _; }
    modifier onlyVerifier()  { require(msg.sender == verifier,  "RoeRegistry: onlyVerifier");  _; }

    constructor(address initialOwner, address commanderAddress, address coreAddr) Ownable(initialOwner) {
        require(commanderAddress != address(0), "RoeRegistry: commander = 0x0");
        require(coreAddr         != address(0), "RoeRegistry: core = 0x0");
        commander = commanderAddress;
        core = IStarknetMessaging(coreAddr);
    }

    function setVerifier(address verifierAddress) external onlyOwner {
        require(verifierAddress != address(0), "RoeRegistry: verifier = 0x0");
        emit VerifierUpdated(verifier, verifierAddress);
        verifier = verifierAddress;
    }

    function setRoeProtocolL2(uint256 l2Addr) external onlyOwner {
        require(l2Addr != 0, "RoeRegistry: l2Addr = 0");
        roeProtocolL2 = l2Addr;
    }

    /// @notice Open a force-protection procedure for a place/asset + dispatch it to L2.
    ///         Reproducible: any procedureId not already open — no global limit,
    ///         no time window.
    /// @param nodeAddresses detector, leader, interceptor, missile (as uint256), in order.
    function openProcedure(
        uint256 procedureId,
        RoeSpec calldata spec,
        uint256[N_NODES] calldata nodeAddresses
    ) external payable onlyCommander {
        require(procedureId != 0,               "RoeRegistry: procedureId = 0");
        require(specs[procedureId].nNodes == 0, "RoeRegistry: procedure exists");
        require(roeProtocolL2 != 0,             "RoeRegistry: L2 addr not set");
        require(spec.nNodes == N_NODES,         "RoeRegistry: nNodes must be 4");
        require(spec.exclRadius > 0,            "RoeRegistry: exclRadius = 0");
        require(spec.closingMin > 0,            "RoeRegistry: closingMin = 0");
        require(spec.minTracks >= 1,            "RoeRegistry: minTracks < 1");

        specs[procedureId] = spec;
        emit ProcedureOpened(procedureId, spec);

        // L1→L2 payload — order MUST match L2 RoeSpec Serde, then Array<ContractAddress>.
        uint256[] memory payload = new uint256[](16);
        payload[0]  = procedureId;                // procedure_id
        payload[1]  = procedureId;                // swarm_id
        payload[2]  = uint256(spec.assetX);
        payload[3]  = uint256(spec.assetY);
        payload[4]  = uint256(spec.exclRadius);
        payload[5]  = uint256(spec.detRadius);
        payload[6]  = uint256(spec.closingMin);
        payload[7]  = uint256(spec.iffRequired);
        payload[8]  = uint256(spec.nNodes);
        payload[9]  = uint256(spec.minTracks);
        payload[10] = uint256(spec.interceptTol);
        payload[11] = N_NODES;                     // Array<ContractAddress> length
        payload[12] = nodeAddresses[0];
        payload[13] = nodeAddresses[1];
        payload[14] = nodeAddresses[2];
        payload[15] = nodeAddresses[3];

        core.sendMessageToL2{value: msg.value}(roeProtocolL2, OPEN_PROCEDURE_SELECTOR, payload);
    }

    /// @notice Record a neutralised threat. MANY per procedure — no single-shot lock.
    function recordNeutralisation(uint256 procedureId, bytes32 swarmHash) external onlyVerifier {
        require(specs[procedureId].nNodes > 0, "RoeRegistry: unknown procedure");
        uint256 idx = _neutralisedChainHashes[procedureId].length;
        _neutralisedChainHashes[procedureId].push(swarmHash);
        neutralisedCount[procedureId] = idx + 1;
        emit ThreatNeutralised(procedureId, idx, swarmHash);
    }

    function getSpec(uint256 procedureId) external view returns (RoeSpec memory) { return specs[procedureId]; }
    function isOpen(uint256 procedureId) external view returns (bool) { return specs[procedureId].nNodes > 0; }
    function neutralisedAt(uint256 procedureId, uint256 index) external view returns (bytes32) {
        return _neutralisedChainHashes[procedureId][index];
    }
}