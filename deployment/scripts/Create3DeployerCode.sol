// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

/**
 * @title Create3DeployerCode
 * @notice The exact creation code of `Create3Deployer`, frozen.
 * @dev Deployment goes through these bytes rather than
 *      `type(Create3Deployer).creationCode` because the deployer's address is a
 *      CREATE2 address over its own creation code: recompiling with a different
 *      solc, optimizer setting or dependency version would move it, and with it
 *      every proxy address on every chain deployed afterwards. Freezing the bytes
 *      makes the address independent of the toolchain instead of dependent on
 *      keeping it unchanged for the length of a rollout.
 *
 *      The bytes are the definition - addresses derive from them.
 *      `Create3Deployer.sol` is their readable form, held in lockstep by
 *      `testFrozenCreationCodeMatchesTheSource`, and the compiler input that
 *      reproduces them byte for byte is archived under
 *      `deployment/reference-builds/Create3Deployer.v1/`.
 */
library Create3DeployerCode {
    bytes internal constant CREATION_CODE =
        hex"60808060405234601557610323908161001a8239f35b5f80fdfe608060405260"
        hex"04361015610011575f80fd5b5f3560e01c8063cdcb760a146100a35763e99718"
        hex"d81461002f575f80fd5b3461009f57604036600319011261009f576004356001"
        hex"600160a01b038116810361009f5761008d61006f610068602093602435906102"
        hex"74565b30906102a4565b600160155260145261d6945f526017601e2060016001"
        hex"60a01b031690565b6040516001600160a01b039091168152f35b5f80fd5b3461"
        hex"009f57604036600319011261009f5760043560243567ffffffffffffffff8111"
        hex"61009f573660238201121561009f5780600401359167ffffffffffffffff8311"
        hex"61009f57366024848401011161009f576100ff8133610274565b9061010d6100"
        hex"6f30846102a4565b3b61022c57505f60206040519461012d82601f19601f8401"
        hex"16018761023e565b808652806024838801960186378501015282511561021d57"
        hex"60405160208101907f73365f5f37365f34f06012573d5f5f3e3d5ffd5b005f52"
        hex"6014600cf3000000008252601c815261017f603c8261023e565b80511561020e"
        hex"5751905ff5916001600160a01b038316156101ef575f918291519082855af115"
        hex"6101ef57600160155260145261d6945f526017601e206001600160a01b031680"
        hex"3b156101e0576040516001600160a01b039091168152602090f35b63173ee2fd"
        hex"60e31b5f5260045ffd5b3d6102035763b06ebf3d60e01b5f5260045ffd5b6040"
        hex"513d5f823e3d90fd5b631328927760e21b5f5260045ffd5b63fa7edf2760e01b"
        hex"5f5260045ffd5b6345d74a5360e11b5f5260045260245ffd5b90601f80199101"
        hex"16810190811067ffffffffffffffff82111761026057604052565b634e487b71"
        hex"60e01b5f52604160045260245ffd5b604080516001600160a01b039092166020"
        hex"830190815282820193909352815261029e60608261023e565b51902090565b60"
        hex"0b91604051917f57a34f6e879358dd76825d6700df87013ad6a3fb43c0d0c602"
        hex"f70a8772c153bd6040840152602083015281520160ff81536055902060016001"
        hex"60a01b03169056fea26469706673582212200974d8e3b248ad74ed2b61383976"
        hex"5ccd0d5bfecc8ee6b6f1cb35f40e17deed1764736f6c63430008230033";
}
