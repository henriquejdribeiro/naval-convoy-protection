// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./RoeRegistry.sol";
import "./IStarkVerifier.sol";

/**
 * @title  RoeVerifier — PoC2 on-chain gate for a STARK-verified RoE kill chain.
 * @notice Coalition 3's relay submits each settled kill chain here. Gates bind the
 *         proof to an open procedure, pin the program + 3 node identities, require
 *         both verdicts, and recompute the output hash from the 13 reported fields.
 *         A procedure has NO time limit and can neutralise VARIOUS threats, so this
 *         is called many times per procedure — once per distinct threat (swarmHash).
 */
contract RoeVerifier is Ownable {
    uint8 public constant N_NODES   = 4;   // detector, leader, interceptor, missile
    uint8 public constant N_SIGNERS = 3;   // detector, leader, interceptor sign; missile is the effector

    mapping(bytes32 => bool) public verifiedFacts;
    function isValid(bytes32 fact) public view returns (bool) { return verifiedFacts[fact]; }
    function _registerFact(bytes32 fact) internal {
        if (!verifiedFacts[fact]) { verifiedFacts[fact] = true; emit FactRegistered(fact); }
    }

    address public relay;                                               // coalition-3 ship (all procedures)
    mapping(uint256 => mapping(uint8 => uint256)) public registeredNodePubkey;  // [procedureId][1..3]
    mapping(uint256 => bytes32) public registeredProgram;               // [procedureId] → pinned roe_verify hash

    RoeRegistry    public immutable registry;
    IStarkVerifier public starkVerifier;

    struct RoeProofRecord {
        bytes32 programHash; bytes32 outputHash;
        uint256 procedureId; uint256 swarmId;
        uint8   engageAuthorised; uint8 threatNeutralised;
        bytes32 swarmHash;   uint256 nSteps;
        uint256 timestamp;   uint256 blockNumber;
    }
    RoeProofRecord[] public proofs;
    uint256 public proofCount;

    // ── the 13 public outputs of roe_verify.cairo, + the two hashes the submitter
    //    derives (programHash, outputHash) and nSteps. Order == serialize_word order.
    struct RoeProofInputs {
        bytes32 programHash;
        bytes32 outputHash;
        uint256 procedureId;        // out 1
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
        bytes32 swarmHash;         // out 13
        uint256 nSteps;
    }

    event FactRegistered(bytes32 indexed factHash);
    event RoeVerified(uint256 indexed proofId, uint256 indexed procedureId, bytes32 factHash, bytes32 swarmHash);
    event RelayUpdated(address indexed previous, address indexed current);

    constructor(address initialOwner, address registryAddr, address relayAddr, address starkVerifierAddr)
        Ownable(initialOwner)
    {
        require(registryAddr      != address(0), "RoeVerifier: registry = 0x0");
        require(relayAddr         != address(0), "RoeVerifier: relay = 0x0");
        require(starkVerifierAddr != address(0), "RoeVerifier: starkVerifier = 0x0");
        registry      = RoeRegistry(registryAddr);
        starkVerifier = IStarkVerifier(starkVerifierAddr);
        relay         = relayAddr;
    }

    function setStarkVerifier(address a) external onlyOwner { require(a != address(0), "0x0"); starkVerifier = IStarkVerifier(a); }
    function setRelay(address a) external onlyOwner {
        require(a != address(0), "RoeVerifier: relay = 0x0");
        emit RelayUpdated(relay, a);
        relay = a;
    }
    function setNodePubkey(uint256 procedureId, uint8 nodeId, uint256 pubkey) external onlyOwner {
        require(nodeId >= 1 && nodeId <= N_SIGNERS, "RoeVerifier: bad nodeId");
        require(pubkey != 0, "RoeVerifier: pubkey = 0");
        registeredNodePubkey[procedureId][nodeId] = pubkey;
    }
    function setProgram(uint256 procedureId, bytes32 programHash) external onlyOwner {
        require(programHash != bytes32(0), "RoeVerifier: programHash = 0");
        registeredProgram[procedureId] = programHash;
    }

    function registerRoeProof(RoeProofInputs calldata inputs)
        external returns (uint256 proofId, bytes32 factHash)
    {
        // 1. Relay whitelist — only coalition 3's relay may submit.
        require(msg.sender == relay, "RoeVerifier: onlyRelay");

        // 2. Procedure sanity.
        RoeRegistry.RoeSpec memory spec = registry.getSpec(inputs.procedureId);
        require(spec.nNodes == N_NODES, "RoeVerifier: unknown procedure");
        require(inputs.swarmId == inputs.procedureId, "RoeVerifier: swarmId != procedureId");

        // 3. RoE-field gate — the proof must match the open order. (No time gate.)
        require(inputs.assetX      == spec.assetX,      "RoeVerifier: wrong assetX");
        require(inputs.assetY      == spec.assetY,      "RoeVerifier: wrong assetY");
        require(inputs.exclRadius  == spec.exclRadius,  "RoeVerifier: wrong exclRadius");
        require(inputs.closingMin  == spec.closingMin,  "RoeVerifier: wrong closingMin");
        require(inputs.iffRequired == spec.iffRequired, "RoeVerifier: wrong iffRequired");

        // 4. Verdict gate — engagement authorised AND threat neutralised.
        require(inputs.engageAuthorised  == 1, "RoeVerifier: not authorised");
        require(inputs.threatNeutralised == 1, "RoeVerifier: not neutralised");

        // 5. Program pin.
        bytes32 expectedProgram = registeredProgram[inputs.procedureId];
        require(expectedProgram != bytes32(0),         "RoeVerifier: program not set");
        require(inputs.programHash == expectedProgram, "RoeVerifier: wrong program");

        // 6. Identity gate — the 3 signing node pubkeys (in-circuit ECDSA already checked).
        require(inputs.detectorPk    == registeredNodePubkey[inputs.procedureId][1], "RoeVerifier: bad detector pk");
        require(inputs.leaderPk      == registeredNodePubkey[inputs.procedureId][2], "RoeVerifier: bad leader pk");
        require(inputs.interceptorPk == registeredNodePubkey[inputs.procedureId][3], "RoeVerifier: bad interceptor pk");

        // 7. Cryptographic gate — reuse the GPS verification the submitter just ran.
        factHash = keccak256(abi.encodePacked(inputs.programHash, inputs.outputHash));
        require(starkVerifier.isValid(factHash), "RoeVerifier: STARK fact not registered");

        // 7b. Output-binding gate — recompute the GPS outputHash from the 13 reported
        //     felts (serialize_word order) so the fields ARE the proof's committed output.
        require(
            keccak256(abi.encodePacked(
                inputs.procedureId,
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
                uint256(inputs.swarmHash)
            )) == inputs.outputHash,
            "RoeVerifier: outputHash != committed fields"
        );

        // 8. Record. Fact-hash dedup is the replay guard now (no single-shot lock):
        //    a different threat ⇒ different swarmHash ⇒ different outputHash ⇒
        //    different fact ⇒ accepted. The SAME proof reverts here.
        require(!verifiedFacts[factHash], "RoeVerifier: proof already registered");
        _registerFact(factHash);
        proofId = proofs.length;
        proofs.push(RoeProofRecord({
            programHash: inputs.programHash, outputHash: inputs.outputHash,
            procedureId: inputs.procedureId, swarmId:    inputs.swarmId,
            engageAuthorised: inputs.engageAuthorised, threatNeutralised: inputs.threatNeutralised,
            swarmHash:   inputs.swarmHash,   nSteps:     inputs.nSteps,
            timestamp:   block.timestamp,    blockNumber: block.number
        }));
        proofCount = proofs.length;
        emit RoeVerified(proofId, inputs.procedureId, factHash, inputs.swarmHash);

        registry.recordNeutralisation(inputs.procedureId, inputs.swarmHash);  // appends (various threats)
    }

    function getProof(uint256 proofId) external view returns (RoeProofRecord memory) {
        require(proofId < proofs.length, "RoeVerifier: invalid proofId");
        return proofs[proofId];
    }
}