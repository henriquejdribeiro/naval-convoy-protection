// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./RoeRegistry.sol";
import "./IStarkVerifier.sol";

/**
 * @title  RoeVerifier — PoC2 on-chain gate for the STARK-verified RoE kill chain.
 * @notice The swarm leader's relay (coalition 3) submits the proof here after the
 *         StarkWare GPS verification registered the fact. Gates bind the proof to
 *         the registered RoE order, pin the program + 3 node identities, require
 *         both verdicts, and recompute the output hash from the 15 reported fields.
 */
contract RoeVerifier is Ownable {
    uint8 public constant N_NODES = 4;              // detector, leader, interceptor, missile
    uint8 public constant N_SIGNERS = 3;            // detector, leader, interceptor sign; missile is the effector

    mapping(bytes32 => bool) public verifiedFacts;
    function isValid(bytes32 fact) public view returns (bool) { return verifiedFacts[fact]; }
    function _registerFact(bytes32 fact) internal {
        if (!verifiedFacts[fact]) { verifiedFacts[fact] = true; emit FactRegistered(fact); }
    }

    mapping(uint256 => address) public relayOf;                          // missionId → relay (coalition-3 ship)
    mapping(uint256 => mapping(uint8 => uint256)) public registeredNodePubkey;  // [missionId][1..3]
    mapping(uint256 => bytes32) public registeredProgram;               // pinned roe_verify program hash

    RoeRegistry    public immutable registry;
    IStarkVerifier public starkVerifier;

    struct RoeProofRecord {
        bytes32 programHash; bytes32 outputHash;
        uint256 missionId;   uint256 swarmId;
        uint8   engageAuthorised; uint8 threatNeutralised;
        bytes32 chainHash;   uint256 nSteps;
        uint256 timestamp;   uint256 blockNumber;
        uint64  tsStart;     uint64 timeWindow;
    }
    RoeProofRecord[] public proofs;
    uint256 public proofCount;

    // ── the 15 public outputs of roe_verify.cairo, + the two hashes the submitter
    //    derives (programHash, outputHash) and nSteps. Order == serialize_word order.
    struct RoeProofInputs {
        bytes32 programHash;
        bytes32 outputHash;
        uint256 missionId;          // out 1
        uint256 swarmId;            // out 2
        uint32  assetX;            // out 3
        uint32  assetY;            // out 4
        uint32  exclRadius;        // out 5
        uint32  closingMin;        // out 6
        uint8   iffRequired;       // out 7
        uint8   engageAuthorised;  // out 8
        uint8   threatNeutralised; // out 9
        uint256 detectorPk;        // out 10
        uint256 leaderPk;          // out 11
        uint256 interceptorPk;     // out 12
        bytes32 chainHash;         // out 13
        uint64  tsStart;           // out 14
        uint64  timeWindow;        // out 15
        uint256 nSteps;
    }

    event FactRegistered(bytes32 indexed factHash);
    event RoeVerified(uint256 indexed proofId, uint256 indexed missionId, bytes32 factHash, bytes32 chainHash);
    event RelayUpdated(uint256 indexed missionId, address indexed previous, address indexed current);

    constructor(address initialOwner, address registryAddr, address relay, address starkVerifierAddr)
        Ownable(initialOwner)
    {
        require(registryAddr      != address(0), "RoeVerifier: registry = 0x0");
        require(relay             != address(0), "RoeVerifier: relay = 0x0");
        require(starkVerifierAddr != address(0), "RoeVerifier: starkVerifier = 0x0");
        registry      = RoeRegistry(registryAddr);
        starkVerifier = IStarkVerifier(starkVerifierAddr);
        relayOf[registry.MISSION_ID()] = relay;
    }

    function setStarkVerifier(address a) external onlyOwner { require(a != address(0), "0x0"); starkVerifier = IStarkVerifier(a); }
    function setRelay(uint256 missionId, address a) external onlyOwner {
        require(a != address(0), "RoeVerifier: relay = 0x0");
        emit RelayUpdated(missionId, relayOf[missionId], a);
        relayOf[missionId] = a;
    }
    function setNodePubkey(uint256 missionId, uint8 nodeId, uint256 pubkey) external onlyOwner {
        require(nodeId >= 1 && nodeId <= N_SIGNERS, "RoeVerifier: bad nodeId");
        require(pubkey != 0, "RoeVerifier: pubkey = 0");
        registeredNodePubkey[missionId][nodeId] = pubkey;
    }
    function setProgram(uint256 missionId, bytes32 programHash) external onlyOwner {
        require(programHash != bytes32(0), "RoeVerifier: programHash = 0");
        registeredProgram[missionId] = programHash;
    }

    function registerRoeProof(RoeProofInputs calldata inputs)
        external returns (uint256 proofId, bytes32 factHash)
    {
        // 1. Relay whitelist — only coalition 3's relay may submit.
        require(msg.sender == relayOf[inputs.missionId], "RoeVerifier: onlyRelay");

        // 2. Mission sanity.
        RoeRegistry.RoeSpec memory spec = registry.getSpec(inputs.missionId);
        require(spec.nNodes == N_NODES, "RoeVerifier: unknown mission");
        require(inputs.swarmId == inputs.missionId, "RoeVerifier: swarmId != missionId");

        // 3. RoE-field gate — the proof must match the registered order.
        require(inputs.assetX      == spec.assetX,      "RoeVerifier: wrong assetX");
        require(inputs.assetY      == spec.assetY,      "RoeVerifier: wrong assetY");
        require(inputs.exclRadius  == spec.exclRadius,  "RoeVerifier: wrong exclRadius");
        require(inputs.closingMin  == spec.closingMin,  "RoeVerifier: wrong closingMin");
        require(inputs.iffRequired == spec.iffRequired, "RoeVerifier: wrong iffRequired");

        // 3b. Freshness gate.
        require(inputs.tsStart    == registry.missionTsStart(inputs.missionId), "RoeVerifier: wrong tsStart");
        require(inputs.timeWindow == spec.timeWindow,                           "RoeVerifier: wrong timeWindow");

        // 4. Verdict gate — the whole point: engagement authorised AND threat neutralised.
        require(inputs.engageAuthorised  == 1, "RoeVerifier: not authorised");
        require(inputs.threatNeutralised == 1, "RoeVerifier: not neutralised");

        // 5. Program pin.
        bytes32 expectedProgram = registeredProgram[inputs.missionId];
        require(expectedProgram != bytes32(0),        "RoeVerifier: program not set");
        require(inputs.programHash == expectedProgram, "RoeVerifier: wrong program");

        // 6. Identity gate — the 3 signing node pubkeys (in-circuit ECDSA already checked).
        require(inputs.detectorPk    == registeredNodePubkey[inputs.missionId][1], "RoeVerifier: bad detector pk");
        require(inputs.leaderPk      == registeredNodePubkey[inputs.missionId][2], "RoeVerifier: bad leader pk");
        require(inputs.interceptorPk == registeredNodePubkey[inputs.missionId][3], "RoeVerifier: bad interceptor pk");

        // 7. Cryptographic gate — reuse the GPS verification the submitter just ran.
        factHash = keccak256(abi.encodePacked(inputs.programHash, inputs.outputHash));
        require(starkVerifier.isValid(factHash), "RoeVerifier: STARK fact not registered");

        // 7b. Output-binding gate — recompute the GPS outputHash from the 15 reported
        //     felts (serialize_word order) so the fields ARE the proof's committed output.
        require(
            keccak256(abi.encodePacked(
                inputs.missionId,
                inputs.swarmId,
                uint256(inputs.assetX),
                uint256(inputs.assetY),
                uint256(inputs.exclRadius),
                uint256(inputs.closingMin),
                uint256(inputs.iffRequired),
                uint256(inputs.engageAuthorised),
                uint256(inputs.threatNeutralised),
                inputs.detectorPk,
                inputs.leaderPk,
                inputs.interceptorPk,
                uint256(inputs.chainHash),
                uint256(inputs.tsStart),
                uint256(inputs.timeWindow)
            )) == inputs.outputHash,
            "RoeVerifier: outputHash != committed fields"
        );

        // 8. Record + flip the mission flag.
        _registerFact(factHash);
        proofId = proofs.length;
        proofs.push(RoeProofRecord({
            programHash: inputs.programHash, outputHash: inputs.outputHash,
            missionId:   inputs.missionId,   swarmId:    inputs.swarmId,
            engageAuthorised: inputs.engageAuthorised, threatNeutralised: inputs.threatNeutralised,
            chainHash:   inputs.chainHash,   nSteps:     inputs.nSteps,
            timestamp:   block.timestamp,    blockNumber: block.number,
            tsStart:     inputs.tsStart,     timeWindow:  inputs.timeWindow
        }));
        proofCount = proofs.length;
        emit RoeVerified(proofId, inputs.missionId, factHash, inputs.chainHash);

        registry.setNeutralised(inputs.missionId, inputs.chainHash);  // reverts if already set
    }

    function getProof(uint256 proofId) external view returns (RoeProofRecord memory) {
        require(proofId < proofs.length, "RoeVerifier: invalid proofId");
        return proofs[proofId];
    }
}