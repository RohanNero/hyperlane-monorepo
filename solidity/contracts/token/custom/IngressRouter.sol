// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import {HypERC20} from "../HypERC20.sol";
import {TypeCasts} from "../../libs/TypeCasts.sol";
import {TokenMessage} from "../libs/TokenMessage.sol";

// ============ ZKsync Constants ============

// Struct according to official zkSync Era interface
struct L2TransactionRequestTwoBridgesOuter {
    uint256 chainId;
    uint256 mintValue;
    uint256 l2Value;
    uint256 l2GasLimit;
    uint256 l2GasPerPubdataByteLimit;
    address refundRecipient;
    address secondBridgeAddress;
    uint256 secondBridgeValue;
    bytes secondBridgeCalldata;
}

// Exact Bridgehub interface
interface IBridgehub {
    function requestL2TransactionTwoBridges(
        L2TransactionRequestTwoBridgesOuter calldata _request
    ) external payable returns (bytes32 canonicalTxHash);

    function l2TransactionBaseCost(
        uint256 _chainId,
        uint256 _gasPrice,
        uint256 _l2GasLimit,
        uint256 _l2GasPerPubdataByteLimit
    ) external view returns (uint256);

    function sharedBridge() external view returns (address);

    // Canonical L1 Asset Router address used as the second bridge sender on L2
    function assetRouter() external view returns (address);
}

// Interface NativeTokenVault
struct TokenApproval {
    address token;
    address spender;
    uint256 amount;
}

interface IGasVault {
    function execute(
        bytes32 messageId,
        address target,
        bytes calldata data,
        uint256 value,
        uint256 maxSpend,
        TokenApproval[] calldata approvals
    ) external returns (bytes memory);
}

/**
 * @title IngressRouter
 * @notice A synthetic token router that bridges tokens from Hyperlane to ZKsys L2 chains via Bridgehub
 * @dev This contract receives tokens via Hyperlane and automatically routes them to ZKsync L2 using the native bridge.
 * It acts as an "ingress point" for cross-chain tokens entering the ZKsys ecosystem from other chains.
 */
interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);

    function transfer(address to, uint256 amount) external returns (bool);
}

contract IngressRouter is HypERC20 {
    using TypeCasts for bytes32;
    using TypeCasts for address;

    // ============ Functions Required by ZKsync ============

    /// @notice Returns the origin token address for ZKsync bridge compatibility
    /// @dev Returns the proxy address (this contract) as it's a synthetic token
    /// @return The address of this contract as the origin token
    function originToken() external view returns (address) {
        return address(this);
    }

    // ============ Events ============

    event IngressProcessed(
        uint32 indexed originDomain,
        bytes32 indexed messageId,
        address indexed token,
        uint256 amount,
        uint256 l2ChainId,
        address recipient
    );

    event MessageQueued(bytes32 indexed messageId, uint32 indexed originDomain);
    event MessageRetried(bytes32 indexed messageId);
    event RateLimitSet(
        address indexed token,
        uint256 limitPerWindow,
        uint256 windowDuration
    );
    event SharedBridgeUpdated(
        address indexed oldBridge,
        address indexed newBridge
    );
    event BridgehubUpdated(
        address indexed oldBridgehub,
        address indexed newBridgehub
    );
    event GasVaultUpdated(address indexed oldVault, address indexed newVault);
    event BridgehubCallFailed(bytes32 indexed messageId, bytes returnData);
    event OriginTokenMetadataSet(string name, string symbol, uint8 decimals);
    event L1ChainIdUpdated(uint256 oldChainId, uint256 newChainId);
    event L2ChainIdUpdated(uint256 oldChainId, uint256 newChainId);
    event L2GasLimitUpdated(uint256 oldLimit, uint256 newLimit);
    event L2GasPerPubdataByteLimitUpdated(uint256 oldLimit, uint256 newLimit);

    // ============ Errors ============

    error RateLimitExceeded(address token, uint256 attempted, uint256 allowed);
    error InvalidDestChainId(uint256 chainId);
    error InvalidRecipient(address recipient);
    error SharedBridgeTransferFailed();
    error InvalidSharedBridge();
    error InvalidBridgehub();
    error InvalidGasVault();
    error MessageNotQueued(bytes32 messageId);
    error TokenApprovalFailed();

    // ============ Structs ============

    struct RateLimit {
        uint256 limitPerWindow;
        uint256 windowDuration;
        uint256 currentWindowStart;
        uint256 currentWindowAmount;
    }

    struct QueuedMessage {
        uint32 originDomain;
        bytes32 sender;
        bytes message;
        bool exists;
    }

    // ============ Mutable Storage ============

    address public assetRouter;
    address public bridgehub;
    uint256 public l1ChainId;
    uint256 public l2ChainId;
    mapping(address => RateLimit) public rateLimits;
    mapping(bytes32 => QueuedMessage) public queuedMessages;
    string private _originTokenName;
    string private _originTokenSymbol;
    uint8 private _originTokenDecimals;
    bool private _originMetadataSet;
    address public gasVault;
    uint256 public l2GasLimit;
    uint256 public l2GasPerPubdataByteLimit;

    // ============ Constructor ============

    /**
     * @param _decimals Number of decimals for the token (typically 18 for most tokens, 6 for USDC)
     * @param _mailbox Hyperlane mailbox address for cross-chain messaging
     * @param _assetRouter ZKsync AssetRouter (SharedBridge) contract address for L1->L2 bridging
     * @param _bridgehub ZKsync Bridgehub contract address for managing cross-chain transactions
     * @param _gasVault gas vault address for paying L2 gas fees
     * @param _l1ChainId L1 chain ID where this IngressRouter contract is deployed (e.g., 1 for Ethereum mainnet)
     * @param _l2ChainId L2 chain ID where tokens will be routed to (e.g., 324 for zkSync Era mainnet)
     */
    constructor(
        uint8 _decimals,
        address _mailbox,
        address _assetRouter,
        address _bridgehub,
        address _gasVault,
        uint256 _l1ChainId,
        uint256 _l2ChainId
    ) HypERC20(_decimals, 1, _mailbox) {
        // Note: In a proxy deployment, constructor state is not used.
        // Use initialize(...) to set contract state on the proxy.
    }

    /**
     * @notice Initializes the IngressRouter with token metadata and router-specific params
     * @dev Overloads HypERC20.initialize with additional parameters required for bridge routing.
     *      Must be called exactly once on the proxy.
     * @param _totalSupply Initial token supply
     * @param _name Token name
     * @param _symbol Token symbol
     * @param _hook Post-dispatch hook address
     * @param _interchainSecurityModule ISM address
     * @param _owner Owner address
     * @param _assetRouter ZKsync asset router address
     * @param _bridgehub ZKsync bridgehub address
     * @param _gasVault ZKsync gas vault address
     * @param _l1ChainId L1 chain id for this deployment
     * @param _l2ChainId L2 chain id destination
     */
    function initialize(
        uint256 _totalSupply,
        string memory _name,
        string memory _symbol,
        address _hook,
        address _interchainSecurityModule,
        address _owner,
        address _assetRouter,
        address _bridgehub,
        address _gasVault,
        uint256 _l1ChainId,
        uint256 _l2ChainId
    ) public initializer {
        super.initialize(
            _totalSupply,
            _name,
            _symbol,
            _hook,
            _interchainSecurityModule,
            _owner
        );

        if (_assetRouter == address(0)) revert InvalidSharedBridge();
        if (_bridgehub == address(0)) revert InvalidBridgehub();
        if (_l1ChainId == 0) revert InvalidDestChainId(_l1ChainId);
        if (_l2ChainId == 0) revert InvalidDestChainId(_l2ChainId);

        assetRouter = _assetRouter;
        bridgehub = _bridgehub;
        l1ChainId = _l1ChainId;
        l2ChainId = _l2ChainId;
        l2GasLimit = 2500000;
        l2GasPerPubdataByteLimit = 800;
    }

    // ============ Bridgehub Routing ============

    function _handle(
        uint32 _origin,
        bytes32,
        bytes calldata _message
    ) internal virtual override {
        bytes32 recipientBytes32 = TokenMessage.recipient(_message);
        uint256 messageAmount = TokenMessage.amount(_message);

        emit ReceivedTransferRemote(_origin, recipientBytes32, messageAmount);

        address recipient = recipientBytes32.bytes32ToAddress();
        uint256 localAmount = _inboundAmount(messageAmount);

        if (recipient == address(0)) revert InvalidRecipient(recipient);
        _checkAndUpdateRateLimit(address(this), localAmount);

        // Mint synthetic tokens to the router so they can be routed through the gas vault/bridgehub pipeline
        _mint(address(this), localAmount);

        bytes32 messageId;
        uint256 chainId = l2ChainId;
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, timestamp())
            mstore(add(ptr, 0x20), recipient)
            mstore(add(ptr, 0x40), localAmount)
            mstore(add(ptr, 0x60), chainId)
            messageId := keccak256(ptr, 0x80)
            mstore(0x40, add(ptr, 0x80))
        }

        _processIngress(
            messageId,
            _origin,
            address(this),
            localAmount,
            l2ChainId,
            recipient
        );
    }

    function retryQueuedMessage(bytes32 messageId) external {
        QueuedMessage storage queued = queuedMessages[messageId];

        if (!queued.exists) revert MessageNotQueued(messageId);

        bytes memory message = queued.message;
        uint32 origin = queued.originDomain;

        bytes32 recipientBytes32;
        assembly {
            recipientBytes32 := mload(add(message, 32))
        }

        uint256 amount;
        assembly {
            amount := mload(add(message, 64))
        }

        bytes memory metadata = new bytes(message.length - 64);
        for (uint256 i = 0; i < metadata.length; i++) {
            metadata[i] = message[i + 64];
        }

        (address token, uint256 queuedDestChainId) = abi.decode(
            metadata,
            (address, uint256)
        );

        address recipient = recipientBytes32.bytes32ToAddress();

        delete queuedMessages[messageId];

        emit MessageRetried(messageId);

        _processIngress(
            messageId,
            origin,
            token,
            amount,
            queuedDestChainId,
            recipient
        );
    }

    function setRateLimit(
        address token,
        uint256 limitPerWindow,
        uint256 windowDuration
    ) external onlyOwner {
        rateLimits[token] = RateLimit({
            limitPerWindow: limitPerWindow,
            windowDuration: windowDuration,
            currentWindowStart: block.timestamp,
            currentWindowAmount: 0
        });
        emit RateLimitSet(token, limitPerWindow, windowDuration);
    }

    function setAssetRouter(address newAssetRouter) external onlyOwner {
        if (newAssetRouter == address(0)) revert InvalidSharedBridge();
        address oldBridge = assetRouter;
        assetRouter = newAssetRouter;
        emit SharedBridgeUpdated(oldBridge, newAssetRouter);
    }

    function setGasVault(address newGasVault) external onlyOwner {
        if (newGasVault == address(0)) revert InvalidGasVault();
        address old = gasVault;
        gasVault = newGasVault;
        emit GasVaultUpdated(old, newGasVault);
    }

    function setBridgehub(address newBridgehub) external onlyOwner {
        if (newBridgehub == address(0)) revert InvalidBridgehub();
        address oldBridgehub = bridgehub;
        bridgehub = newBridgehub;
        emit BridgehubUpdated(oldBridgehub, newBridgehub);
    }

    function setL1ChainId(uint256 newChainId) external onlyOwner {
        if (newChainId == 0) revert InvalidDestChainId(newChainId);
        uint256 oldChainId = l1ChainId;
        l1ChainId = newChainId;
        emit L1ChainIdUpdated(oldChainId, newChainId);
    }

    function setL2ChainId(uint256 newChainId) external onlyOwner {
        if (newChainId == 0) revert InvalidDestChainId(newChainId);
        uint256 oldChainId = l2ChainId;
        l2ChainId = newChainId;
        emit L2ChainIdUpdated(oldChainId, newChainId);
    }

    function setL2GasLimit(uint256 newLimit) external onlyOwner {
        uint256 oldLimit = l2GasLimit;
        l2GasLimit = newLimit;
        emit L2GasLimitUpdated(oldLimit, newLimit);
    }

    function setL2GasPerPubdataByteLimit(uint256 newLimit) external onlyOwner {
        uint256 oldLimit = l2GasPerPubdataByteLimit;
        l2GasPerPubdataByteLimit = newLimit;
        emit L2GasPerPubdataByteLimitUpdated(oldLimit, newLimit);
    }

    function _processIngress(
        bytes32 messageId,
        uint32 origin,
        address token,
        uint256 amount,
        uint256 _destChainId,
        address recipient
    ) internal {
        if (IERC20Minimal(token).balanceOf(address(this)) < amount) {
            _queueMessage(
                messageId,
                origin,
                token,
                amount,
                _destChainId,
                recipient
            );
            return;
        }

        // Transfer tokens to GasVault so it can approve AssetRouter and call Bridgehub
        bool success = IERC20Minimal(token).transfer(gasVault, amount);
        require(success, "Token transfer failed");

        // Prepare and execute the bridge transaction
        _executeBridgeTransaction(
            messageId,
            origin,
            token,
            amount,
            _destChainId,
            recipient
        );
    }

    function _executeBridgeTransaction(
        bytes32 messageId,
        uint32 origin,
        address token,
        uint256 amount,
        uint256 _destChainId,
        address recipient
    ) internal {
        address assetRouterAddress = IBridgehub(bridgehub).assetRouter();

        // Calculate gas cost
        uint256 txBaseCost = IBridgehub(bridgehub).l2TransactionBaseCost(
            _destChainId,
            tx.gasprice,
            l2GasLimit,
            l2GasPerPubdataByteLimit
        );

        bytes memory callData;
        TokenApproval[] memory approvals;

        {
            // Scope to free up stack space
            L2TransactionRequestTwoBridgesOuter
                memory request = L2TransactionRequestTwoBridgesOuter({
                    chainId: _destChainId,
                    mintValue: txBaseCost,
                    l2Value: 0,
                    l2GasLimit: l2GasLimit,
                    l2GasPerPubdataByteLimit: l2GasPerPubdataByteLimit,
                    refundRecipient: recipient,
                    secondBridgeAddress: assetRouterAddress,
                    secondBridgeValue: 0,
                    secondBridgeCalldata: abi.encode(token, amount, recipient)
                });

            callData = abi.encodeWithSelector(
                IBridgehub.requestL2TransactionTwoBridges.selector,
                request
            );
        }

        // Prepare token approval
        approvals = new TokenApproval[](1);
        approvals[0] = TokenApproval({
            token: token,
            spender: assetRouterAddress,
            amount: amount
        });

        try
            IGasVault(gasVault).execute(
                messageId,
                bridgehub,
                callData,
                txBaseCost,
                txBaseCost,
                approvals
            )
        {
            emit IngressProcessed(
                origin,
                messageId,
                token,
                amount,
                _destChainId,
                recipient
            );
        } catch (bytes memory returnData) {
            _queueMessage(
                messageId,
                origin,
                token,
                amount,
                _destChainId,
                recipient
            );
            emit BridgehubCallFailed(messageId, returnData);
        }
    }

    function _queueMessage(
        bytes32 messageId,
        uint32 origin,
        address token,
        uint256 amount,
        uint256 _destChainId,
        address recipient
    ) internal {
        bytes memory metadata = abi.encode(token, _destChainId);
        bytes memory message = TokenMessage.format(
            recipient.addressToBytes32(),
            amount,
            metadata
        );

        queuedMessages[messageId] = QueuedMessage({
            originDomain: origin,
            sender: bytes32(0),
            message: message,
            exists: true
        });

        emit MessageQueued(messageId, origin);
    }

    function _checkAndUpdateRateLimit(address token, uint256 amount) internal {
        RateLimit storage limit = rateLimits[token];
        if (limit.limitPerWindow == 0) return;
        if (
            block.timestamp >= limit.currentWindowStart + limit.windowDuration
        ) {
            limit.currentWindowStart = block.timestamp;
            limit.currentWindowAmount = 0;
        }
        uint256 newAmount = limit.currentWindowAmount + amount;
        if (newAmount > limit.limitPerWindow) {
            revert RateLimitExceeded(token, newAmount, limit.limitPerWindow);
        }
        limit.currentWindowAmount = newAmount;
    }

    receive() external payable {}
}
