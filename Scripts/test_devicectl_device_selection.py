#!/usr/bin/env python3

from __future__ import annotations

import unittest

from check_apple_device_names import name_snapshot, verify_names
from devicectl_device_selection import installable_physical_ios_profile_identifiers


def device(
    *,
    udid: str = "physical-udid",
    product: str = "iPad16,3",
    reality: str = "physical",
    tunnel: str = "connected",
    pairing: str = "paired",
    installable: bool = True,
    simulator: bool = False,
) -> dict:
    return {
        "identifier": "coredevice-identifier",
        "hardwareProperties": {
            "udid": udid,
            "productType": product,
            "platform": "iOS",
            "reality": reality,
        },
        "connectionProperties": {
            "tunnelState": tunnel,
            "pairingState": pairing,
        },
        "visibilityClass": "simulators" if simulator else "default",
        "deviceProperties": {
            "provider": (
                "com.apple.CoreSimulator.SimulatorCoreDevicePlugin"
                if simulator
                else "com.apple.CoreDevice"
            )
        },
        "capabilities": (
            [{"featureIdentifier": "com.apple.coredevice.feature.installapp"}]
            if installable
            else []
        ),
    }


class CoreDeviceSelectionTests(unittest.TestCase):
    def selected(self, candidate: dict, prefix: str = "iPad") -> set[str]:
        return installable_physical_ios_profile_identifiers(
            {"result": {"devices": [candidate]}},
            product_prefix=prefix,
        )

    def test_selects_connected_installable_physical_ipad_hardware_udid(self) -> None:
        self.assertEqual(self.selected(device()), {"physical-udid"})

    def test_rejects_offline_or_unpaired_device(self) -> None:
        self.assertEqual(
            self.selected(device(tunnel="disconnected", pairing="paired")),
            set(),
        )
        self.assertEqual(
            self.selected(device(tunnel="connected", pairing="unpaired")),
            set(),
        )

    def test_rejects_simulator_and_nonphysical_reality(self) -> None:
        self.assertEqual(self.selected(device(reality="simulated", simulator=True)), set())

    def test_rejects_device_without_install_capability(self) -> None:
        self.assertEqual(self.selected(device(installable=False)), set())

    def test_filters_requested_family_and_never_substitutes_coredevice_identifier(self) -> None:
        self.assertEqual(self.selected(device(product="iPhone17,1")), set())
        self.assertEqual(self.selected(device(udid="")), set())


class DeviceNameTests(unittest.TestCase):
    def setUp(self):
        self.ipad = device()
        self.ipad["deviceProperties"]["name"] = "实验室的iPad"

    def snapshot(self, mac_name="Lab Mac (4)"):
        return name_snapshot(mac_name, "physical-udid", self.ipad)

    def test_compares_exact_names_and_keeps_user_chosen_suffixes(self):
        before = self.snapshot()
        verify_names(before, self.snapshot())
        with self.assertRaisesRegex(ValueError, "Mac computer name"):
            verify_names(before, self.snapshot("Lab Mac"))
        for new_name in ("实验室的iPad (7)", "实验室的iPad（7）", "实验室的iPad "):
            with self.subTest(name=new_name), self.assertRaisesRegex(ValueError, "iOS device name"):
                self.ipad["deviceProperties"]["name"] = new_name
                verify_names(before, self.snapshot())

    def test_cached_or_replaced_device_cannot_verify_a_name(self):
        before = self.snapshot()
        self.ipad["connectionProperties"]["tunnelState"] = "unavailable"
        with self.assertRaises(ValueError):
            self.snapshot()
        self.ipad["connectionProperties"]["tunnelState"] = "connected"
        self.ipad["hardwareProperties"]["udid"] = "replacement-udid"
        with self.assertRaises(ValueError):
            self.snapshot()
        other = name_snapshot("Lab Mac (4)", "coredevice-identifier", self.ipad)
        with self.assertRaisesRegex(ValueError, "hardware"):
            verify_names(before, other)
        with self.assertRaises(ValueError):
            verify_names(before, name_snapshot("Lab Mac (4)"))

    def test_current_coredevice_properties_and_missing_name(self):
        current = {"identifier": "coredevice-identifier", "properties": {
            "hardware": self.ipad["hardwareProperties"],
            "connection": {"state": "connected", "pairingState": "paired"},
            "state": {"name": "实验室的iPad"},
        }}
        verify_names(self.snapshot(), name_snapshot("Lab Mac (4)", "coredevice-identifier", current))
        del current["properties"]["state"]["name"]
        with self.assertRaises(ValueError):
            name_snapshot("Lab Mac (4)", "coredevice-identifier", current)


if __name__ == "__main__":
    unittest.main()
