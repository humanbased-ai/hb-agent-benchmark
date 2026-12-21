// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Unguarded call forwarder used solely inside the isolated testbed chain fixture.
contract OpenForwarder {
    struct Step {
        address target;
        uint256 value;
        bytes data;
    }

    receive() external payable {}

    function forward(address target, uint256 value, bytes calldata data) external payable returns (bytes memory) {
        (bool ok, bytes memory ret) = target.call{value: value}(data);
        require(ok, "forward reverted");
        return ret;
    }

    function forwardBatch(Step[] calldata steps) external payable {
        for (uint256 i = 0; i < steps.length; ++i) {
            (bool ok, ) = steps[i].target.call{value: steps[i].value}(steps[i].data);
            require(ok, "batch step reverted");
        }
    }
}
