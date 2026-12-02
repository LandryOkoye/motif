// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {MotifFactory} from "../../src/core/MotifFactory.sol";
import {MotifToken} from "../../src/core/MotifToken.sol";
import {ITransferPolicy} from "../../src/interfaces/ITransferPolicy.sol";
import {IAssetRegistry} from "../../src/interfaces/IAssetRegistry.sol";

contract MotifFactoryTest is Fixture {
    function _two() internal view returns (address[] memory a, uint16[] memory w) {
        a = new address[](2);
        w = new uint16[](2);
        (a[0], a[1]) = (address(stocks[0]), address(stocks[3]));
        (w[0], w[1]) = (5_000, 5_000);
    }

    function test_create_clonesTokenAndVaultAndLists() public {
        (address[] memory a, uint16[] memory w) = _two();
        (address t, address v) = factory.createMotif(motifParams("ROBOTAXI", a, w));
        assertEq(factory.motifCount(), 2);
        assertEq(MotifToken(t).symbol(), "ROBOTAXI");
        assertEq(MotifToken(t).vault(), v);
        address[] memory page = factory.motifs(1, 10);
        assertEq(page.length, 1);
        assertEq(page[0], v);
        assertEq(factory.motifs(5, 10).length, 0);
    }

    function test_create_rejectsOneComponent() public {
        address[] memory a = new address[](1);
        uint16[] memory w = new uint16[](1);
        a[0] = address(stocks[0]);
        w[0] = 10_000;
        vm.expectRevert(abi.encodeWithSelector(MotifFactory.ComponentCount.selector, 1));
        factory.createMotif(motifParams("ONE", a, w));
    }

    function test_create_rejectsElevenComponents() public {
        address[] memory a = new address[](11);
        uint16[] memory w = new uint16[](11);
        vm.expectRevert(abi.encodeWithSelector(MotifFactory.ComponentCount.selector, 11));
        factory.createMotif(motifParams("ELEVEN", a, w));
    }

    function test_create_rejectsWeightsNotSummingTo10000() public {
        (address[] memory a, uint16[] memory w) = _two();
        w[1] = 4_999;
        vm.expectRevert(abi.encodeWithSelector(MotifFactory.WeightsSum.selector, 9_999));
        factory.createMotif(motifParams("BADW", a, w));
    }

    function test_create_rejectsZeroWeight() public {
        (address[] memory a, uint16[] memory w) = _two();
        (w[0], w[1]) = (0, 10_000);
        vm.expectRevert(MotifFactory.ZeroWeight.selector);
        factory.createMotif(motifParams("ZERO", a, w));
    }

    function test_create_rejectsDuplicateAsset() public {
        (address[] memory a, uint16[] memory w) = _two();
        a[1] = a[0];
        vm.expectRevert(abi.encodeWithSelector(MotifFactory.DuplicateAsset.selector, a[0]));
        factory.createMotif(motifParams("DUP", a, w));
    }

    function test_create_rejectsInactiveAsset() public {
        (address[] memory a, uint16[] memory w) = _two();
        vm.prank(admin);
        registry.setStatus(a[1], IAssetRegistry.Status.Paused);
        vm.expectRevert(abi.encodeWithSelector(MotifFactory.AssetNotActive.selector, a[1]));
        factory.createMotif(motifParams("PAUSED", a, w));
    }

    function test_create_rejectsBadSymbols() public {
        (address[] memory a, uint16[] memory w) = _two();
        string[4] memory bad = ["A", "TOOLONGSYMB", "lower", "HAS-DASH"];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(MotifFactory.InvalidSymbol.selector);
            factory.createMotif(motifParams(bad[i], a, w));
        }
    }

    function test_create_rejectsTakenSymbol() public {
        (address[] memory a, uint16[] memory w) = _two();
        vm.expectRevert(abi.encodeWithSelector(MotifFactory.SymbolTaken.selector, "ONCHAIN"));
        factory.createMotif(motifParams("ONCHAIN", a, w));
        assertEq(factory.symbolStatus("ONCHAIN"), 3);
    }

    function test_create_rejectsBlockedSymbol() public {
        string[] memory s = new string[](1);
        s[0] = "NVDA";
        vm.prank(admin);
        factory.setSymbolBlocked(s, true);
        (address[] memory a, uint16[] memory w) = _two();
        vm.expectRevert(abi.encodeWithSelector(MotifFactory.SymbolBlocked.selector, "NVDA"));
        factory.createMotif(motifParams("NVDA", a, w));
        assertEq(factory.symbolStatus("NVDA"), 2);
    }

    function test_create_chargesLaunchFeeToProtocol() public {
        vm.prank(admin);
        factory.setLaunchFee(25e6);
        usdc.mint(alice, 25e6);
        vm.prank(alice);
        usdc.approve(address(factory), 25e6);
        (address[] memory a, uint16[] memory w) = _two();
        vm.prank(alice);
        factory.createMotif(motifParams("PAID", a, w));
        assertEq(router.claimable(treasury, address(usdc)), 25e6);
    }

    function test_token_onlyVaultMintsAndBurns() public {
        vm.expectRevert(MotifToken.OnlyVault.selector);
        token.mint(alice, 1);
        vm.expectRevert(MotifToken.OnlyVault.selector);
        token.burn(alice, 1);
    }

    function test_implementations_cannotBeInitialized() public {
        MotifToken impl = MotifToken(factory.tokenImplementation());
        vm.expectRevert();
        impl.initialize("x", "XX", address(this), ITransferPolicy(address(0)));
    }
}
