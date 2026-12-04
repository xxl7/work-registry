// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {SeedVRFRegistry} from "../../src/SeedVRFRegistry.sol";
import {WorkToken} from "../../src/WorkToken.sol";

// Fork-smoke против LIVE Sepolia для VRF-варианта:
//   anvil --fork-url https://ethereum-sepolia-rpc.publicnode.com --port 8546
//   forge test --match-contract ForkSmokeVRF --fork-url http://localhost:8546
// Запрос к НАСТОЯЩЕМУ координатору на форке проверяет всю live-конфигурацию
// (consumer подписки, native-баланс, keyHash) без траты средств: оплата VRF
// списывается только при исполнении, а исполнение с форка оракул не видит.
contract ForkSmokeVRFTest is Test {
    SeedVRFRegistry constant registry = SeedVRFRegistry(0x4E60ac7b35BF6367fdd676Ca23895070568aD0B1);
    WorkToken constant token = WorkToken(0xAa6ADC0FCF31084D3aaC60E88B35287649844c01);
    address constant SAFE = 0x4C6E76a56051a2E10a3aA008D98bcf53908A354a;
    address constant COORDINATOR = 0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B;
    uint256 constant SUB_ID = 114101360327175305765793752454323071225172603349128324532398262593015888325605;
    bytes32 constant KEY_HASH = 0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae;

    function testFork_VrfLinkage() public view {
        assertTrue(address(registry).code.length > 0, "no registry code");
        assertTrue(address(token).code.length > 0, "no token code");
        assertEq(address(registry.workToken()), address(token), "token link");
        assertEq(registry.owner(), SAFE, "owner is Safe");
        assertFalse(registry.paused(), "not paused");
        assertEq(registry.disputeCount(), 0, "virgin registry");
        // VRF-иммутабельные
        assertEq(registry.vrfSubId(), SUB_ID, "subId");
        assertEq(address(registry.vrfCoordinator()), COORDINATOR, "coordinator");
        assertTrue(registry.vrfNativePayment(), "native payment");
        assertEq(registry.vrfKeyHash(), KEY_HASH, "keyHash");
    }

    // Настоящий координатор принимает запрос от реестра на live-состоянии:
    // consumer добавлен, подписка существует, native-баланс есть, keyHash
    // зарегистрирован. requestId записан, фоллбэк НЕ включился.
    // (disputeId 0 используется как пробный: на форке это безопасно —
    // состояние форка не попадает в live.)
    function testFork_VrfRequestAcceptedByLiveCoordinator() public {
        assertTrue(registry.vrfRequestIdOf(0) == 0, "precondition: no request yet");
        registry.ensureVrfSeed(0);

        uint256 requestId = registry.vrfRequestIdOf(0);
        assertTrue(requestId != 0, "request recorded by coordinator");
        assertFalse(registry.vrfFallbackOf(0), "no fallback: live config accepted");
        assertEq(registry.vrfWordOf(requestId), 0, "word pending (fulfillment is off-chain)");

        // повторный ensure на тот же (нулевой) раунд — AlreadyRequested
        vm.expectRevert(SeedVRFRegistry.AlreadyRequested.selector);
        registry.ensureVrfSeed(0);
    }
}
