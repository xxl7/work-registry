// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {WorkRegistryV6} from "../../src/WorkRegistryV6.sol";
import {WorkToken} from "../../src/WorkToken.sol";

// Fork-smoke against LIVE Sepolia state:
//   anvil --fork-url https://ethereum-sepolia-rpc.publicnode.com
//   forge test --match-contract ForkSmokeTest --fork-url http://localhost:8546
// Pranks of the Safe are legal: fork state is local, nothing is broadcast.
// Registry owner is the 2-of-3 Safe; a prank from the Safe address reproduces
// exactly what execTransaction does (call with msg.sender = Safe).
contract ForkSmokeTest is Test {
    WorkRegistryV6 constant registry = WorkRegistryV6(0x50121a8d13D3fDc6bb4822Ec8CB7A02477F8dAC3);
    WorkToken constant token = WorkToken(0xAa6ADC0FCF31084D3aaC60E88B35287649844c01);
    address constant SAFE = 0x4C6E76a56051a2E10a3aA008D98bcf53908A354a;

    bytes4 constant ENFORCED_PAUSE = bytes4(keccak256("EnforcedPause()"));

    function _isPauseRevert(bytes memory reason) internal pure returns (bool) {
        return reason.length >= 4 && bytes4(reason) == ENFORCED_PAUSE;
    }

    function testFork_RegistryLinkage() public view {
        assertTrue(address(registry).code.length > 0, "no registry code");
        assertTrue(address(token).code.length > 0, "no token code");
        assertEq(address(registry.workToken()), address(token), "token link");
        assertEq(registry.owner(), SAFE, "owner");
        assertFalse(registry.paused(), "not paused on live state");
        assertEq(registry.disputeCount(), 0, "fresh registry: no disputes");
        assertEq(registry.JUROR_STAKE(), 0.5 ether, "JUROR_STAKE");
        assertEq(registry.MIN_JURY_REP(), 50, "MIN_JURY_REP");
        assertEq(token.symbol(), "WORK", "symbol");
    }

    // V6.11 getters answer on live code and never revert.
    function testFork_CommitRevealGetters() public view {
        assertEq(registry.commits(0, SAFE), bytes32(0), "empty commit");
        assertFalse(registry.revealed(0, SAFE), "not revealed");
    }

    // Full pause matrix on live bytecode: incoming must revert with
    // EnforcedPause, escape functions must never revert with it.
    function testFork_PauseMatrix() public {
        assertFalse(registry.paused(), "precondition: not paused");

        vm.prank(SAFE);
        registry.pause();
        assertTrue(registry.paused(), "paused after pause()");

        vm.expectRevert();
        vm.prank(SAFE);
        registry.pause(); // second pause reverts (whenNotPaused on pause)

        // (1) incoming must revert with EnforcedPause
        vm.expectRevert(ENFORCED_PAUSE);
        vm.prank(address(0xB0B));
        registry.submitWork(0, "ipfs://fork-smoke", 0);

        // (2) escape must not revert with EnforcedPause
        vm.prank(address(0xB0B));
        try registry.withdraw() {
        // success is legal: withdraw is an escape function
        }
        catch (bytes memory reason) {
            assertFalse(_isPauseRevert(reason), "escape hit EnforcedPause");
        }

        // --- unpause ---
        vm.prank(SAFE);
        registry.unpause();
        assertFalse(registry.paused(), "unpaused");

        vm.expectRevert();
        vm.prank(SAFE);
        registry.unpause(); // unpause while not paused reverts

        // after unpause, incoming reverts for any reason EXCEPT pause
        vm.prank(address(0xB0B));
        try registry.submitWork(0, "ipfs://fork-smoke", 0) {
            revert("must revert: project 0 does not exist");
        } catch (bytes memory reason) {
            assertFalse(_isPauseRevert(reason), "EnforcedPause after unpause");
        }
    }

    function testFork_PauseOnlyOwner() public {
        vm.expectRevert();
        vm.prank(address(0xB0B));
        registry.pause();
    }
}
