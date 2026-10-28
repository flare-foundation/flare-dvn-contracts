// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

// The wiring is the output worth reading, and there is no address recorder here
// to parse it.
// solhint-disable no-console

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {IOAppCore} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IMessageLibManager, SetConfigParam} from
    "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {UlnConfig} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {ExecutorConfig, SendLibBase} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/SendLibBase.sol";

/**
 * @title WireMyOFT
 * @notice Points one chain's `MyOFT` at its counterpart on another: the peer it
 *         accepts messages from, the libraries it routes through, the largest
 *         message it may send, and the ULN config naming the DVN that must
 *         verify them.
 * @dev Run once per chain, per remote chain. Every call is skipped when the
 *      chain already holds the intended value, so a partial run is finished by
 *      running it again rather than by working out where it stopped.
 *
 *      Two authorities, both the same account here: `setPeer` is the token's
 *      owner, and everything on the endpoint is the OApp's delegate. The run
 *      checks it holds both before sending anything, because a partial wiring
 *      is worse than none - the send side would quote and burn against a
 *      config the receive side does not honour.
 */
contract WireMyOFT is Script {
    uint32 internal constant EXECUTOR_CONFIG_TYPE = 1;
    uint32 internal constant ULN_CONFIG_TYPE = 2;

    /// The DVN's packet ceiling less the 113-byte header and guid. A larger
    /// send takes a nonce the DVN never verifies, blocking the route behind it.
    uint32 internal constant MAX_MESSAGE_SIZE = 4096 - 113;

    /// What the OApp asks of the DVN. The DVN enforces its own floor from its
    /// source config regardless, so this cannot weaken verification; it is set
    /// to match rather than to sit below it and mislead a reader.
    uint64 internal constant CONFIRMATIONS = 2;

    function run(
        string calldata _expectedNetwork,
        address _token,
        uint32 _remoteEid,
        address _peer,
        address _dvn
    )
        external
    {
        address sender = msg.sender;
        string memory network = _network();
        require(
            _isOnChain(_expectedNetwork, network),
            string.concat("network mismatch: asked for ", _expectedNetwork, ", the RPC is ", network)
        );
        require(_token.code.length > 0, "no MyOFT at the local address on this chain");
        require(_peer != address(0), "peer is required");
        require(_dvn.code.length > 0, "no DVN at the given address on this chain");

        string memory config = vm.readFile(string.concat("deployment/chain-config/", _expectedNetwork, ".json"));
        address receiveLib = vm.parseJsonAddress(config, ".receiveUln302");
        address[] memory sendLibs = vm.parseJsonAddressArray(config, ".sendLibs");
        require(sendLibs.length > 0, "this chain has no send library, so nothing can be sent from it");
        address sendLib = sendLibs[0];

        IMessageLibManager endpoint = IMessageLibManager(IOAppCore(_token).endpoint());
        require(Ownable(_token).owner() == sender, "signer does not own the token, so cannot setPeer");
        require(
            _delegateOf(address(endpoint), _token) == sender,
            "signer is not the OApp's endpoint delegate, so cannot set libraries or config"
        );

        console2.log(string.concat("NETWORK:    ", _expectedNetwork));
        console2.log(string.concat("TOKEN:      ", vm.toString(_token)));
        console2.log(string.concat("PEER:       ", vm.toString(_peer), " on eid ", vm.toString(uint256(_remoteEid))));
        console2.log(string.concat("DVN:        ", vm.toString(_dvn)));

        vm.startBroadcast(sender);
        _setPeer(_token, _remoteEid, _peer);
        _setLibraries(endpoint, _token, _remoteEid, sendLib, receiveLib);
        _setMessageCap(endpoint, _token, _remoteEid, sendLib);
        _setUln(endpoint, _token, _remoteEid, sendLib, "send", _dvn);
        _setUln(endpoint, _token, _remoteEid, receiveLib, "receive", _dvn);
        vm.stopBroadcast();

        console2.log("WIRED: this chain now accepts from, and sends to, its peer through the DVN");
    }

    function _setPeer(
        address _token,
        uint32 _remoteEid,
        address _peer
    )
        internal
    {
        bytes32 wanted = bytes32(uint256(uint160(_peer)));
        if (IOAppCore(_token).peers(_remoteEid) == wanted) {
            console2.log("  peer already set");
            return;
        }
        IOAppCore(_token).setPeer(_remoteEid, wanted);
        console2.log("  peer set");
    }

    /// @dev Both libraries are set explicitly rather than left to the
    ///      endpoint's defaults: the default send library is what decides
    ///      whether `assignJob` reaches our DVN at all, since the DVN accepts
    ///      that call only from a library it has allowlisted.
    function _setLibraries(
        IMessageLibManager _endpoint,
        address _token,
        uint32 _remoteEid,
        address _sendLib,
        address _receiveLib
    )
        internal
    {
        // `getSendLibrary` answers with the library in effect, which is the
        // endpoint's default when the OApp has set none - so matching it is not
        // the same as having chosen it, and a chain left on the default follows
        // LayerZero the day they change theirs.
        bool sendChosen = !_endpoint.isDefaultSendLibrary(_token, _remoteEid);
        if (sendChosen && _endpoint.getSendLibrary(_token, _remoteEid) == _sendLib) {
            console2.log("  send library already set");
        } else {
            _endpoint.setSendLibrary(_token, _remoteEid, _sendLib);
            console2.log("  send library set");
        }
        (address current, bool isDefault) = _endpoint.getReceiveLibrary(_token, _remoteEid);
        if (current == _receiveLib && !isDefault) {
            console2.log("  receive library already set");
        } else {
            // No grace period: nothing has been received through a previous
            // library, so there is no in-flight traffic to keep serving.
            _endpoint.setReceiveLibrary(_token, _remoteEid, _receiveLib, 0);
            console2.log("  receive library set");
        }
    }

    /// @dev Read from the library's own record: the endpoint's answer falls back
    ///      to LayerZero's default cap when the OApp has set none. The executor
    ///      is carried over, so zero keeps following LayerZero's default.
    function _setMessageCap(
        IMessageLibManager _endpoint,
        address _token,
        uint32 _remoteEid,
        address _sendLib
    )
        internal
    {
        (uint32 cap, address executor) = SendLibBase(_sendLib).executorConfigs(_token, _remoteEid);
        if (cap == MAX_MESSAGE_SIZE) {
            console2.log("  message size cap already set");
            return;
        }
        bytes memory encoded = abi.encode(ExecutorConfig({maxMessageSize: MAX_MESSAGE_SIZE, executor: executor}));
        SetConfigParam[] memory params = new SetConfigParam[](1);
        params[0] = SetConfigParam({eid: _remoteEid, configType: EXECUTOR_CONFIG_TYPE, config: encoded});
        _endpoint.setConfig(_token, _sendLib, params);
        console2.log("  message size cap set");
    }

    function _setUln(
        IMessageLibManager _endpoint,
        address _token,
        uint32 _remoteEid,
        address _lib,
        string memory _side,
        address _dvn
    )
        internal
    {
        address[] memory required = new address[](1);
        required[0] = _dvn;
        UlnConfig memory uln = UlnConfig({
            confirmations: CONFIRMATIONS,
            requiredDVNCount: 1,
            optionalDVNCount: 0,
            optionalDVNThreshold: 0,
            requiredDVNs: required,
            optionalDVNs: new address[](0)
        });
        bytes memory encoded = abi.encode(uln);

        if (keccak256(_endpoint.getConfig(_token, _lib, _remoteEid, ULN_CONFIG_TYPE)) == keccak256(encoded)) {
            console2.log(string.concat("  ", _side, " ULN config already set"));
            return;
        }
        SetConfigParam[] memory params = new SetConfigParam[](1);
        params[0] = SetConfigParam({eid: _remoteEid, configType: ULN_CONFIG_TYPE, config: encoded});
        _endpoint.setConfig(_token, _lib, params);
        console2.log(string.concat("  ", _side, " ULN config set"));
    }

    /// @dev `delegates` is not on IMessageLibManager, and the whole endpoint
    ///      interface is not worth importing for one getter.
    function _delegateOf(
        address _endpoint,
        address _oapp
    )
        internal view
        returns (address)
    {
        (bool ok, bytes memory out) =
            _endpoint.staticcall(abi.encodeWithSignature("delegates(address)", _oapp));
        require(ok && out.length == 32, "endpoint does not report a delegate for this OApp");
        return abi.decode(out, (address));
    }

    /// @dev Restated rather than shared with the deploy scripts: a mock's
    ///      wiring must not be able to drag their network tables with it.
    function _network() internal view returns (string memory) {
        uint256 chainId = block.chainid;
        if (chainId == 114) {
            return "coston2";
        }
        if (chainId == 11155111) {
            return "sepolia";
        }
        if (chainId == 421614) {
            return "arbitrum-sepolia";
        }
        if (chainId == 14) {
            return "flare";
        }
        if (chainId == 1) {
            return "ethereum";
        }
        revert("unsupported chain id");
    }

    /// @dev `_name` is `_chain` itself or `<_chain>-staging`.
    function _isOnChain(
        string memory _name,
        string memory _chain
    )
        internal pure
        returns (bool)
    {
        bytes32 name = keccak256(bytes(_name));
        return name == keccak256(bytes(_chain)) || name == keccak256(bytes(string.concat(_chain, "-staging")));
    }
}
