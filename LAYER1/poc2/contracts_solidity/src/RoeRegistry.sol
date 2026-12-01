// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";

interface IStarknetMessaging {
    function sendMessageToL2(uint256 toAddress, uint256 selector, uint256[] calldata payload)
        external payable returns (bytes32 msgHash, uint256 nonce);
}

/**
 * @title  RoeRegistry — PoC2 force-protection mission registry (single swarm)
 * @notice The coalition records the Rules of Engagement here and bridges them to
 *         L2 (roe_protocol.open_mission). Verdict storage is written only by the
 *         bound RoeVerifier once the STARK settles.
 */
contract RoeRegistry is Ownable {
    uint256 public constant MISSION_ID = 1;             // single swarm
    uint8   public constant N_NODES   = 4;              // detector, leader, interceptor, missile
    // starknet_keccak("open_mission") — same handler name as PoC1.
    uint256 public constant OPEN_MISSION_SELECTOR =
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
        uint64 timeWindow;    // seconds
    }

    // ── anchors ──────────────────────────────────────────────────────────
    address public immutable commander;            // only caller allowed to deploy()
    IStarknetMessaging public immutable core;      // the swarm's L1→L2 StarkWare core

    address public verifier;                        // bound RoeVerifier (verdict writer)
    uint256 public roeProtocolL2;                   // L2 roe_protocol address (deploy destination)

    mapping(uint256 => RoeSpec) public specs;
    mapping(uint256 => uint64)  public missionTsStart;   // bound by the Verifier's freshness gate
    mapping(uint256 => bool)    public neutralised;      // THE end flag
    mapping(uint256 => bytes32) public neutralisedChainHash;

    event MissionDeployed(uint256 indexed missionId, RoeSpec spec);
    event ThreatNeutralised(uint256 indexed missionId, bytes32 chainHash);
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

    /// @notice Record the RoE order + dispatch open_mission to the swarm's Madara.
    /// @param nodeAddresses detector, leader, interceptor, missile (as uint256), in order.
    function deploy(RoeSpec calldata spec, uint256[N_NODES] calldata nodeAddresses, uint256 tsStart)
        external payable onlyCommander
    {
        require(specs[MISSION_ID].nNodes == 0, "RoeRegistry: already deployed");
        require(roeProtocolL2 != 0,            "RoeRegistry: L2 addr not set");
        require(spec.nNodes == N_NODES,        "RoeRegistry: nNodes must be 4");
        require(spec.exclRadius > 0,           "RoeRegistry: exclRadius = 0");
        require(spec.closingMin > 0,           "RoeRegistry: closingMin = 0");
        require(spec.minTracks >= 1,           "RoeRegistry: minTracks < 1");
        require(spec.timeWindow > 0,           "RoeRegistry: timeWindow = 0");
        require(tsStart > 0,                   "RoeRegistry: tsStart = 0");

        specs[MISSION_ID] = spec;
        missionTsStart[MISSION_ID] = uint64(tsStart);
        emit MissionDeployed(MISSION_ID, spec);

        // L1→L2 payload — order MUST match L2 RoeSpec Serde, then Array<CA>.
        uint256[] memory payload = new uint256[](18);
        payload[0]  = MISSION_ID;                 // mission_id
        payload[1]  = MISSION_ID;                 // swarm_id
        payload[2]  = uint256(spec.assetX);
        payload[3]  = uint256(spec.assetY);
        payload[4]  = uint256(spec.exclRadius);
        payload[5]  = uint256(spec.detRadius);
        payload[6]  = uint256(spec.closingMin);
        payload[7]  = uint256(spec.iffRequired);
        payload[8]  = uint256(spec.nNodes);
        payload[9]  = uint256(spec.minTracks);
        payload[10] = uint256(spec.interceptTol);
        payload[11] = uint256(spec.timeWindow);
        payload[12] = tsStart;                    // ts_start
        payload[13] = N_NODES;                    // Array<ContractAddress> length
        payload[14] = nodeAddresses[0];
        payload[15] = nodeAddresses[1];
        payload[16] = nodeAddresses[2];
        payload[17] = nodeAddresses[3];

        core.sendMessageToL2{value: msg.value}(roeProtocolL2, OPEN_MISSION_SELECTOR, payload);
    }

    function setNeutralised(uint256 missionId, bytes32 chainHash) external onlyVerifier {
        require(specs[missionId].nNodes > 0, "RoeRegistry: unknown mission");
        require(!neutralised[missionId],     "RoeRegistry: already neutralised");
        neutralised[missionId] = true;
        neutralisedChainHash[missionId] = chainHash;
        emit ThreatNeutralised(missionId, chainHash);
    }

    function getSpec(uint256 missionId) external view returns (RoeSpec memory) { return specs[missionId]; }
    function isNeutralised(uint256 missionId) external view returns (bool) { return neutralised[missionId]; }
}