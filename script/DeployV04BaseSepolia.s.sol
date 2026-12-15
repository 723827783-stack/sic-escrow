// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";

/// @notice Deploys the v0.4 DRAFT (SICEscrowV04) to Base Sepolia only. There is no mainnet path.
/// @dev Testnet only: requires chain id 84532, always passes mainnetEnabled = false, and refuses Circle's Base
///      mainnet USDC address. Does not deploy a mock token. Does not log PRIVATE_KEY.
///      Env: PRIVATE_KEY, USDC_ADDRESS (Base Sepolia USDC), FEE_RECIPIENT, ARBITER, optional FEE_BPS (default 50),
///      REVIEW_WINDOW (default 3 days), MAX_TASK_AMOUNT (<= 100e6), MAX_TOTAL_ESCROWED (<= 1_000e6).
///      Example (not run by this repo's tooling):
///      forge script script/DeployV04BaseSepolia.s.sol --rpc-url base_sepolia --broadcast
contract DeployV04BaseSepolia is Script {
    uint256 internal constant BASE_SEPOLIA = 84532;
    address internal constant BASE_MAINNET_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    function run() external returns (SICEscrowV04 escrow) {
        if (block.chainid != BASE_SEPOLIA) revert("DeployV04BaseSepolia: Base Sepolia (84532) only");
        address usdc = vm.envAddress("USDC_ADDRESS");
        if (usdc == BASE_MAINNET_USDC) revert("DeployV04BaseSepolia: refusing Base mainnet USDC");

        address treasury = vm.envAddress("FEE_RECIPIENT");
        address arbiter = vm.envAddress("ARBITER");

        uint256 feeRaw = vm.envOr("FEE_BPS", uint256(50));
        if (feeRaw > type(uint16).max) revert("DeployV04BaseSepolia: FEE_BPS does not fit in uint16");
        uint256 reviewRaw = vm.envOr("REVIEW_WINDOW", uint256(3 days));
        if (reviewRaw > type(uint64).max) revert("DeployV04BaseSepolia: REVIEW_WINDOW does not fit in uint64");

        uint256 taskCap = vm.envOr("MAX_TASK_AMOUNT", uint256(100e6));
        uint256 tvlCap = vm.envOr("MAX_TOTAL_ESCROWED", uint256(1_000e6));
        if (taskCap == 0 || taskCap > 100e6) revert("DeployV04BaseSepolia: MAX_TASK_AMOUNT exceeds the hard ceiling");
        if (tvlCap == 0 || tvlCap > 1_000e6) {
            revert("DeployV04BaseSepolia: MAX_TOTAL_ESCROWED exceeds the hard ceiling");
        }
        if (taskCap > tvlCap) revert("DeployV04BaseSepolia: MAX_TASK_AMOUNT exceeds MAX_TOTAL_ESCROWED");

        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(deployerKey);
        escrow = new SICEscrowV04(usdc, treasury, arbiter, uint16(feeRaw), uint64(reviewRaw), false);
        // Lower the total cap first so the task cap never exceeds it.
        if (tvlCap != escrow.maxTotalEscrowed()) {
            if (taskCap > tvlCap || escrow.maxTaskAmount() > tvlCap) escrow.setMaxTaskAmount(taskCap);
            escrow.setMaxTotalEscrowed(tvlCap);
        }
        if (taskCap != escrow.maxTaskAmount()) escrow.setMaxTaskAmount(taskCap);
        vm.stopBroadcast();

        console2.log("ESCROW_V04", address(escrow));
        console2.log("USDC", usdc);
        console2.log("CHAIN_ID", block.chainid);
        console2.log("MAINNET_ENABLED", uint256(0));
        console2.log("FEE_BPS", feeRaw);
        console2.log("REVIEW_WINDOW", reviewRaw);
        console2.log("MAX_TASK_AMOUNT", escrow.maxTaskAmount());
        console2.log("MAX_TOTAL_ESCROWED", escrow.maxTotalEscrowed());
        console2.log("DRAFT_NOT_AUDITED", uint256(1));
    }
}
