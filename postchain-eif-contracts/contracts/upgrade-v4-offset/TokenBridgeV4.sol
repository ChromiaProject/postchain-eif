// SPDX-License-Identifier: GPL-3.0-only
pragma solidity 0.8.24;

// Upgradeable implementations
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";

import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

// Internal libraries
import "../Postchain.sol";
import "../IValidator.sol";

/// @notice
/// TokenBridgeV4 is identical to TokenBridge except TokenBridgeV4 has a second initializer to support updating the withdrawOffset variable once.

// This contract is upgradeable. This imposes restrictions on how storage layout can be modified once it is deployed
// Some instructions are also not allowed. Read more at: https://docs.openzeppelin.com/upgrades-plugins/1.x/writing-upgradeable
// Note: To enhance the security & decentralization, we should call transferOwnership() to external multi-sig owner after deploy the smart contract
contract TokenBridgeV4 is Initializable, PausableUpgradeable, Ownable2StepUpgradeable, ReentrancyGuardUpgradeable {

    using Postchain for bytes32;
    using MerkleProof for bytes32[];
    using SafeERC20 for IERC20;

    mapping(IERC20 => bool) public _allowedToken;
    mapping(bytes32 => Withdraw) public _withdraw;
    IValidator public validator;
    uint256 public networkId;
    bool public isMassExit;
    Postchain.PostchainBlock public massExitBlock;
    uint256 public withdrawTimeOffset;      // @dev Block time in seconds

    bytes32 internal blockchainRid;         // @dev Postchain/Chromia blockchain RID
    bool public isBlockchainRidFinalized;   // @dev Flag to track if blockchain RID is finalized

    // Each postchain event will be used to claim only one time.
    mapping(bytes32 => bool) internal _events;

    uint8 public version;                   // @dev Bridge contract version.

    enum Status {
        Uninitialized, // to prevent creating empty Withdraw objects by unused hash in unpendingWithdraw()
        Pending,
        Withdrawable,
        Withdrawn,
        PostchainWithdrawn
    }

    struct Withdraw {
        IERC20 token;
        address beneficiary;
        uint256 amount;
        uint256 block_time;
        uint postchain_height;
        Status status;
    }

    event Initialize(IValidator indexed _validator, uint256 _withdrawTimeOffset, uint8 version);
    event InitializeV4(uint256 _withdrawTimeOffset);
    event SetBlockchainRid(bytes32 rid);
    event BlockchainRidFinalized(bytes32 rid);
    event AllowToken(IERC20 indexed token);
    event TriggerMassExit(uint indexed height, bytes32 indexed blockRid);
    event PendingWithdraw(bytes32 indexed hash);
    event UnpendingWithdraw(bytes32 indexed hash);
    event FundedERC20(address indexed sender, IERC20 indexed token, uint amount);
    event DepositedERC20(address indexed sender, IERC20 indexed token, uint amount, bytes32 accountID);
    event WithdrawRequest(address indexed beneficiary, IERC20 indexed token, uint256 value, uint height, bytes32 blockRid);
    event WithdrawRequestHash(bytes32 indexed hash);
    event Withdrawal(address indexed beneficiary, IERC20 indexed token, uint256 value);
    event WithdrawalHash(bytes32 indexed hash);
    event WithdrawalToPostchain(bytes32 indexed hash);
    event LinkAccountID(address indexed sender, bytes32 accountID, bool isContract);

    modifier isAllowToken(IERC20 token) {
        require(_allowedToken[token], "TokenBridge: [redacted] allow token");
        _;
    }

    modifier whenMassExit() {
        require(isMassExit, "TokenBridge: [redacted] exit was not triggered yet");
        _;
    }

    modifier whenNotMassExit() {
        require(!isMassExit, "TokenBridge: [redacted] is not allowed during mass exit");
        _;
    }

    modifier onlyValidator() {
        require(validator.isValidator(msg.sender), "TokenBridge: [redacted] is not a validator.");
        _;
    }

    function initialize(IValidator _validator, uint256 _withdrawTimeOffset) public initializer {
        require(address(_validator) != address(0), "TokenBridge: [redacted] address is invalid");
        __Ownable_init(msg.sender);
        __Pausable_init();
        __ReentrancyGuard_init();

        uint256 id;
        assembly {
            id := chainid()
        }
        networkId = id;
        validator = _validator;
        withdrawTimeOffset = _withdrawTimeOffset;
        isBlockchainRidFinalized = false;
        version = 3;
        emit Initialize(_validator, _withdrawTimeOffset, version);
    }

    /**
     * @dev Initialize V4 with withdraw time offset
     * @param _withdrawTimeOffset The time offset for withdrawals in seconds. Must be greater than 0.
     * @custom:oz-upgrades-validate-as-initializer
     */
    function initializeV4(uint256 _withdrawTimeOffset) public reinitializer(4) {
        require(version == 3, "TokenBridgeV4: [redacted] initialized as version 3");
        require(_withdrawTimeOffset > 0, "TokenBridgeV4: [redacted] time offset must be greater than 0");
        withdrawTimeOffset = _withdrawTimeOffset;
        version = 4;
        emit InitializeV4(_withdrawTimeOffset);
    }

    function renounceOwnership() public override view onlyOwner {
        revert("TokenBridge: [redacted] ownership is not allowed");
    }

    function setBlockchainRid(bytes32 rid) public onlyOwner {
        require(!isBlockchainRidFinalized, "TokenBridge: [redacted] rid has been finalized");
        require(rid != bytes32(0), "TokenBridge: [redacted] rid is invalid");
        blockchainRid = rid;
        emit SetBlockchainRid(rid);
    }

    // Function to finalize blockchain RID
    function finalizeBlockchainRid() public onlyOwner {
        require(!isBlockchainRidFinalized, "TokenBridge: [redacted] rid has been already finalized");
        require(blockchainRid != bytes32(0), "TokenBridge: [redacted] rid is not set");
        isBlockchainRidFinalized = true;
        emit BlockchainRidFinalized(blockchainRid);
    }

    function pause() onlyValidator public {
        _pause();
    }

    function unpause() public onlyOwner {
        _unpause();
    }

    function allowToken(IERC20 token) public onlyOwner {
        require(address(token) != address(0), "TokenBridge: token [redacted] is invalid");
        _allowedToken[token] = true;
        emit AllowToken(token);
    }

    function pendingWithdraw(bytes32 _hash) onlyOwner public {
        require(_hash != bytes32(0), "TokenBridge: [redacted] hash is invalid");
        Withdraw storage wd = _withdraw[_hash];
        require(wd.status == Status.Withdrawable, "TokenBridge: [redacted] request status is not withdrawable");
        wd.status = Status.Pending;
        emit PendingWithdraw(_hash);
    }

    function unpendingWithdraw(bytes32 _hash) public onlyOwner {
        require(_hash != bytes32(0), "TokenBridge: [redacted] hash is invalid");
        Withdraw storage wd = _withdraw[_hash];
        require(wd.status == Status.Pending, "TokenBridge: [redacted] request status is not pending");
        wd.status = Status.Withdrawable;
        emit UnpendingWithdraw(_hash);
    }

    /**
     * @dev admin need to fund enough token for bridge; otherwise, user cannot claim
     * and they might need to withdraw back to postchain.
     */
    function fund(IERC20 token, uint256 amount) public virtual isAllowToken(token) onlyOwner returns (bool) {
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit FundedERC20(msg.sender, token, amount);
        return true;
    }

    /**
     * @dev Deposit tokens from an EOA. The recipient account on Chromia is derived from the sender's address.
     * Smart contracts should use depositToAccountID() to specify an explicit recipient.
     */
    function deposit(IERC20 token, uint256 amount) public isAllowToken(token) whenNotPaused whenNotMassExit onlyEOA returns (bool) {
        transferDeposit(token, amount);
        emit DepositedERC20(msg.sender, token, amount, 0x0); // accountID will be determined from sender
        return true;
    }

    function isContract(address addr) internal view returns (bool) {
        // Note: We are aware of the fact that this might return false even when the address is a contract.
        // It is fine for our purposes. We want to prevent EOA from calling depositToAccountID.
        return addr.code.length > 0;
    }

    function isDelegatedEOA(address addr) internal view returns (bool) {
        // EIP-7702 delegation designator: 0xef0100 || address (23 bytes). EIP-3541 forbids deploying 0xEF-prefixed code.
        bytes memory code = addr.code;
        return code.length == 23 && code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00;
    }

    modifier onlyContract() {
        require(isContract(msg.sender), "TokenBridge: [redacted] contract can call this function");
        _;
    }

    modifier onlyEOA() {
        require(!isContract(msg.sender) || isDelegatedEOA(msg.sender), "TokenBridge: [redacted] EOA can call this function");
        _;
    }

    /**
     * @dev Deposit tokens to a specific account ID. Restricted to smart contracts only.
     * EOA users must use deposit() where the recipient is derived from their address.
     * This prevents users from accidentally specifying wrong account IDs.
     * The calling contract is responsible for correctly managing recipient account IDs.
     */
    function depositToAccountID(IERC20 token, uint256 amount, bytes32 accountID) public
        isAllowToken(token)
        whenNotPaused
        whenNotMassExit
        onlyContract
        returns (bool)
    {
        require(accountID != bytes32(0), "TokenBridge: [redacted] accountID, cannot be zero.");
        transferDeposit(token, amount);
        emit DepositedERC20(msg.sender, token, amount, accountID);
        return true;
    }

    function linkAccountID(bytes32 accountID) external {
        emit LinkAccountID(msg.sender, accountID, isContract(msg.sender));
    }

    function transferDeposit(IERC20 token, uint256 amount) internal virtual {
        token.safeTransferFrom(msg.sender, address(this), amount);
    }

    /**
     * @dev signers should be order ascending
     */
    function withdrawRequest(
        bytes memory _event,
        Data.Proof memory eventProof,
        bytes memory blockHeader,
        bytes[] memory sigs,
        address[] memory signers,
        Data.ExtraProofData memory extraProof
    ) external whenNotMassExit whenNotPaused nonReentrant {
        (uint height, bytes32 blockRid) = _withdrawRequest(eventProof, blockHeader, sigs, signers, extraProof);
        _events[eventProof.leaf] = _updateWithdraw(eventProof.leaf, _event, height, blockRid); // mark the event hash was already used.
    }

    function _withdrawRequest(
        Data.Proof memory eventProof,
        bytes memory blockHeader,
        bytes[] memory sigs,
        address[] memory signers,
        Data.ExtraProofData memory extraProof
    ) internal view returns (uint, bytes32) {
        require(blockchainRid != bytes32(0), "TokenBridge: [redacted] rid is not set");
        require(_events[eventProof.leaf] == false, "TokenBridge: [redacted] hash was already used");

        require(Hash.hashGtvBytes64Leaf(extraProof.leaf) == extraProof.hashedLeaf, "Postchain: invalid EIF extra data");
        (uint height, bytes32 blockRid) = Postchain.verifyBlockHeader(blockchainRid, blockHeader, extraProof, Postchain.EIF_KEY_MERKLE_HASH);
        bytes32 eventRoot = MerkleProof.bytesToBytes32(extraProof.leaf, 0);
        if (!validator.isValidSignatures(blockRid, sigs, signers)) revert("TokenBridge: [redacted] signature is invalid");
        if (!MerkleProof.verify(eventProof.merkleProofs, eventProof.leaf, eventProof.position, eventRoot)) revert("TokenBridge: [redacted] merkle proof");

        return (height, blockRid);
    }

    function _updateWithdraw(bytes32 hash, bytes memory _event, uint height, bytes32 blockRid) internal returns (bool) {
        Withdraw storage wd = _withdraw[hash];
        {
            (IERC20 token, address beneficiary, uint256 amount, uint256 discriminator) = hash.verifyEvent(_event);
            Postchain.verifyDiscriminator(networkId, address(this), discriminator);
            require(_allowedToken[token], "TokenBridge: [redacted] allow token");
            require(amount > 0, "TokenBridge: [redacted] amount to make request withdraw");
            wd.token = [redacted];
            wd.beneficiary = beneficiary;
            wd.amount = amount;
            wd.postchain_height = height;
            wd.block_time = block.timestamp + withdrawTimeOffset;
            wd.status = Status.Withdrawable;
            _withdraw[hash] = wd;
            emit WithdrawRequest(beneficiary, token, amount, height, blockRid);
            emit WithdrawRequestHash(hash);
        }
        return true;
    }

    function withdraw(bytes32 _hash, address payable beneficiary) external whenNotMassExit whenNotPaused nonReentrant {
        Withdraw storage wd = _withdraw[_hash];
        require(wd.beneficiary == beneficiary, "TokenBridge: [redacted] fund for the beneficiary");
        require(wd.block_time <= block.timestamp, "TokenBridge: [redacted] mature enough to withdraw the fund");
        require(wd.status == Status.Withdrawable, "TokenBridge: [redacted] is pending or was already claimed");
        wd.status = Status.Withdrawn;
        uint value = wd.amount;
        wd.amount = 0;
        // only support user to withdraw the token that be funded enough on the EVM bridge
        transferWithdraw(wd.token, beneficiary, value);
        emit Withdrawal(beneficiary, wd.token, value);
        emit WithdrawalHash(_hash);
    }

    function transferWithdraw(IERC20 token, address beneficiary, uint value) internal virtual {
        token.safeTransfer(beneficiary, value);
    }

    /**
     * @dev user can withdraw token back to postchain if they cannot withdraw on EVM chain
     */
    function withdrawToPostchain(bytes32 _hash) external whenNotPaused nonReentrant {
        Withdraw storage wd = _withdraw[_hash];
        require(wd.beneficiary == msg.sender, "TokenBridge: [redacted] fund for the beneficiary");
        require(wd.block_time <= block.timestamp, "TokenBridge: [redacted] mature enough to withdraw the fund");
        require(wd.status == Status.Withdrawable, "TokenBridge: [redacted] is pending or was already claimed");
        wd.status = Status.PostchainWithdrawn;
        uint amount = wd.amount;
        wd.amount = 0;
        emit DepositedERC20(msg.sender, wd.token, amount, 0x0); // accountID will be determined from sender
        emit WithdrawalToPostchain(_hash);
    }
}
