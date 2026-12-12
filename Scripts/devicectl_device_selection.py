#!/usr/bin/env python3
"""Typed CoreDevice selection helpers shared by release evidence producers."""

from __future__ import annotations


INSTALL_APPLICATION_CAPABILITY = "com.apple.coredevice.feature.installapp"
SIMULATOR_PROVIDER = "com.apple.CoreSimulator.SimulatorCoreDevicePlugin"


def _mapping(value: object) -> dict:
    return value if isinstance(value, dict) else {}


def _string(value: object) -> str:
    return value.strip() if isinstance(value, str) else ""


def _nested(value: object, *keys: str) -> object:
    for key in keys:
        if not isinstance(value, dict):
            return None
        value = value.get(key)
    return value


def _properties(device: dict, current: str, legacy: str) -> dict:
    return {**_mapping(device.get(legacy)), **_mapping(_nested(device, "properties", current))}


def _device_type(hardware: dict) -> str:
    evidence = (
        hardware.get("deviceType"),
        hardware.get("productType"),
        hardware.get("marketingName"),
    )
    return " ".join(
        text
        for value in evidence
        if (text := _string(value).lower())
    )


def _is_paired_physical_ios_device(device: dict) -> bool:
    connection = _properties(device, "connection", "connectionProperties")
    tunnel_state = _string(connection.get("state", connection.get("tunnelState"))).lower()
    pairing_state = _string(connection.get("pairingState")).lower()
    if tunnel_state != "connected" or pairing_state != "paired":
        return False

    hardware = _properties(device, "hardware", "hardwareProperties")
    visibility = _string(device.get("visibilityClass")).lower()
    provider = _string(_nested(device, "deviceProperties", "provider"))
    if (
        _string(hardware.get("reality")).lower() != "physical"
        or visibility == "simulators"
        or provider == SIMULATOR_PROVIDER
    ):
        return False

    return (
        _string(hardware.get("platform")) == "iOS"
        or _device_type(hardware).startswith(("ipad", "iphone"))
    )


def is_connected_physical_ios_device(device: object) -> bool:
    if not isinstance(device, dict) or not _is_paired_physical_ios_device(device):
        return False
    capabilities = device.get("capabilities")
    return isinstance(capabilities, list) and any(
        isinstance(capability, dict)
        and capability.get("featureIdentifier") == INSTALL_APPLICATION_CAPABILITY
        for capability in capabilities
    )


def _hardware_udid(device: dict) -> str:
    return _string(_properties(device, "hardware", "hardwareProperties").get("udid")) or _string(
        _nested(device, "deviceProperties", "udid")
    )


def connected_ios_device_name(device: object, target: str) -> tuple[str, str]:
    if not isinstance(device, dict) or not _is_paired_physical_ios_device(device):
        raise ValueError("Cannot read a live name from the paired physical iOS device")
    udid = _hardware_udid(device)
    identifiers = (udid.casefold(), _string(device.get("identifier")).casefold())
    if not udid or not target or target.casefold() not in identifiers:
        raise ValueError("CoreDevice returned a different or missing hardware identity")
    name = _properties(device, "state", "deviceProperties").get("name")
    if not isinstance(name, str) or not name.strip():
        raise ValueError("CoreDevice did not return the iOS device name")
    return udid.casefold(), name


def installable_physical_ios_profile_identifiers(
    payload: object, *, product_prefix: str
) -> set[str]:
    result = _mapping(_mapping(payload).get("result"))
    devices = result.get("devices")
    if not isinstance(devices, list):
        return set()
    requested = product_prefix.strip().lower()
    identifiers: set[str] = set()
    for device in devices:
        if not is_connected_physical_ios_device(device):
            continue
        assert isinstance(device, dict)
        hardware = _properties(device, "hardware", "hardwareProperties")
        if requested and not _device_type(hardware).startswith(requested):
            continue
        # Provisioning profiles contain hardware UDIDs, not CoreDevice's
        # transient `identifier`; bind only to explicit device UDID fields.
        udid = _hardware_udid(device)
        if udid:
            identifiers.add(udid)
    return identifiers
