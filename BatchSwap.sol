// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/*
BatchSwap.sol

A simple on-chain *batching* contract intended to reduce MEV front-running and sandwich attack surface
by collecting user swap intents during a submission window and executing a single aggregated swap
through a DEX router (e.g., Uniswap V2/V3 router) once the window closes. The aggregated swap's
output is then distributed back to participants pro-rata.

This is an illustrative mitigation pattern — it reduces incentive for mempool-based front-running
because individual orders are not directly broadcast to the public mempool. It is not a complete
solution and should be audited and adapted to production needs (fee handling, slippage tolerance,
robust order matching, replay protections, private relaying, gas reimbursements, etc).

NOTES:
- Users must approve this contract to spend their input token(s) before submitting an order.
- This contract assumes a single input token and a single output token per batch (for simplicity).
- The contract interacts with an external DEX router; adapt the router interface to your DEX.
*/

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address owner) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface IUniswapV2Router02 {
    // For simplicity we use this function — adapt as needed.
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external;
}

contract BatchSwap {
    struct Order {
        address user;
        uint256 amountIn;       // amount of input token deposited
        uint256 minAmountOut;   // user's minimum acceptable amount out (protects against slippage)
    }

    // --- Config ---
    address public owner;
    IERC20 public inputToken;
    IERC20 public outputToken;
    IUniswapV2Router02 public router;

    uint256 public submissionWindow; // number of blocks to accept orders per batch
    uint256 public currentBatchId;
    uint256 public batchStartBlock;

    // --- Batches ---
    mapping(uint256 => Order[]) public ordersByBatch;
    mapping(uint256 => uint256) public totalInByBatch;
    mapping(uint256 => bool) public batchExecuted;

    // --- Events ---
    event OrderSubmitted(uint256 indexed batchId, address indexed user, uint256 amountIn, uint256 minAmountOut);
    event BatchExecuted(uint256 indexed batchId, uint256 totalIn, uint256 totalOut);
    event Withdrawal(address indexed user, uint256 indexed batchId, uint256 amountOut);

    modifier onlyOwner() {
        require(msg.sender == owner, "only owner");
        _;
    }

    constructor(
        address _inputToken,
        address _outputToken,
        address _router,
        uint256 _submissionWindowBlocks
    ) {
        owner = msg.sender;
        inputToken = IERC20(_inputToken);
        outputToken = IERC20(_outputToken);
        router = IUniswapV2Router02(_router);
        submissionWindow = _submissionWindowBlocks;
        currentBatchId = 1;
        batchStartBlock = block.number;
    }

    /// @notice Submit a swap order to the current batch.
    /// @param amountIn amount of input token to swap (caller must approve contract first)
    /// @param minAmountOut minimum acceptable output token amount for user's order
    function submitOrder(uint256 amountIn, uint256 minAmountOut) external {
        require(amountIn > 0, "amountIn zero");
        require(block.number <= batchStartBlock + submissionWindow, "submission window closed");

        // Pull tokens in
        bool ok = inputToken.transferFrom(msg.sender, address(this), amountIn);
        require(ok, "transferFrom failed");

        ordersByBatch[currentBatchId].push(Order({
            user: msg.sender,
            amountIn: amountIn,
            minAmountOut: minAmountOut
        }));

        totalInByBatch[currentBatchId] += amountIn;

        emit OrderSubmitted(currentBatchId, msg.sender, amountIn, minAmountOut);
    }

    /// @notice Execute the current batch by performing a single aggregated swap on the DEX.
    /// Anyone can call this after the submission window ends.
    /// @dev This function performs a swap of totalInByBatch[currentBatchId] input tokens into output tokens
    /// and records distribution amounts in a simple pull-based mechanism (users withdraw their share).
    function executeBatch(address[] calldata path, uint256 deadline) external {
        uint256 batchId = currentBatchId;
        require(!batchExecuted[batchId], "batch already executed");
        require(block.number > batchStartBlock + submissionWindow, "submission window still open");

        uint256 totalIn = totalInByBatch[batchId];
        require(totalIn > 0, "no orders in batch");

        // Approve router to spend input tokens (if needed)
        // Note: for gas-efficiency, consider using an infinite approval pattern set once by owner/admin.
        require(inputToken.approve(address(router), totalIn), "approve failed");

        // Determine a conservative minAmountOut for the aggregated swap.
        // We compute the minimum across all user-specified minAmountOut values proportionally.
        // For simplicity, require that aggregated minOut = sum(minAmountOut) * (totalIn / totalIn) = sum(minAmountOut).
        uint256 aggregatedMinOut = 0;
        Order[] storage orders = ordersByBatch[batchId];
        for (uint i = 0; i < orders.length; i++) {
            aggregatedMinOut += orders[i].minAmountOut;
        }

        // Execute aggregated swap: all input tokens -> output tokens
        // The router will send tokens to this contract (address(this)).
        router.swapExactTokensForTokensSupportingFeeOnTransferTokens(
            totalIn,
            aggregatedMinOut,
            path,
            address(this),
            deadline
        );

        uint256 totalOut = outputToken.balanceOf(address(this));
        require(totalOut >= aggregatedMinOut, "insufficient output");

        // Mark executed
        batchExecuted[batchId] = true;

        emit BatchExecuted(batchId, totalIn, totalOut);

        // Advance to next batch
        currentBatchId += 1;
        batchStartBlock = block.number;
    }

    /// @notice Withdraw your share of output tokens for a specific executed batch.
    /// Users must call this to claim their proportionate output.
    function withdraw(uint256 batchId) external {
        require(batchExecuted[batchId], "batch not executed");
        Order[] storage orders = ordersByBatch[batchId];

        // Find user's allocated output by summing their input and distributing proportionally.
        uint256 userIn = 0;
        uint256 totalIn = totalInByBatch[batchId];

        for (uint i = 0; i < orders.length; i++) {
            if (orders[i].user == msg.sender) {
                userIn += orders[i].amountIn;
                // zero out to prevent double-withdrawal
                orders[i].amountIn = 0;
                orders[i].user = address(0);
            }
        }

        require(userIn > 0, "no funds to withdraw");

        uint256 totalOut = outputToken.balanceOf(address(this));
        // The contract may hold output tokens from multiple batches; compute proportion by historic totals.
        // For safety we assume the contract only holds outputs for this batch after execution.
        // Distribution: userOut = totalOut * userIn / totalIn
        uint256 userOut = (totalOut * userIn) / totalIn;
        require(userOut > 0, "userOut zero");

        require(outputToken.transfer(msg.sender, userOut), "transfer failed");

        emit Withdrawal(msg.sender, batchId, userOut);
    }

    // --- Admin functions ---

    function setSubmissionWindow(uint256 blocks) external onlyOwner {
        submissionWindow = blocks;
    }

    function setRouter(address _router) external onlyOwner {
        router = IUniswapV2Router02(_router);
    }

    function setInputOutputTokens(address _input, address _output) external onlyOwner {
        inputToken = IERC20(_input);
        outputToken = IERC20(_output);
    }

    // Emergency: allow owner to rescue ERC20 tokens mistakenly sent (use with caution)
    function rescueToken(address token, address to, uint256 amount) external onlyOwner {
        IERC20(token).transfer(to, amount);
    }

    // --- View helpers ---

    function ordersCount(uint256 batchId) external view returns (uint256) {
        return ordersByBatch[batchId].length;
    }
}
