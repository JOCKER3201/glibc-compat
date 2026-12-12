"""List the Vulkan physical devices seen by the process's libvulkan.so.1.

Used by sandbox-check.sh with the GNOME runtime's (glibc) python, so the
Vulkan loader, the ICD manifests and the driver all come from the glibc side.
"""

import ctypes
import sys

VK_STRUCTURE_TYPE_APPLICATION_INFO = 0
VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO = 1
VK_API_VERSION_1_3 = (1 << 22) | (3 << 12)

# VkPhysicalDeviceProperties: apiVersion, driverVersion, vendorID, deviceID,
# deviceType (uint32 each), then char deviceName[256]; the rest is not needed.
OFFSET_VENDOR = 8
OFFSET_TYPE = 16
OFFSET_NAME = 20
NAME_SIZE = 256


class ApplicationInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_int),
        ("pNext", ctypes.c_void_p),
        ("pApplicationName", ctypes.c_char_p),
        ("applicationVersion", ctypes.c_uint32),
        ("pEngineName", ctypes.c_char_p),
        ("engineVersion", ctypes.c_uint32),
        ("apiVersion", ctypes.c_uint32),
    ]


class InstanceCreateInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_int),
        ("pNext", ctypes.c_void_p),
        ("flags", ctypes.c_uint32),
        ("pApplicationInfo", ctypes.POINTER(ApplicationInfo)),
        ("enabledLayerCount", ctypes.c_uint32),
        ("ppEnabledLayerNames", ctypes.c_void_p),
        ("enabledExtensionCount", ctypes.c_uint32),
        ("ppEnabledExtensionNames", ctypes.c_void_p),
    ]


def main() -> int:
    vk = ctypes.CDLL("libvulkan.so.1")
    app = ApplicationInfo(
        VK_STRUCTURE_TYPE_APPLICATION_INFO, None, b"glibc-compat-check", 1, None, 0, VK_API_VERSION_1_3
    )
    info = InstanceCreateInfo(VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, None, 0, ctypes.pointer(app), 0, None, 0, None)
    instance = ctypes.c_void_p()
    result = vk.vkCreateInstance(ctypes.byref(info), None, ctypes.byref(instance))
    if result != 0:
        print(f"vkCreateInstance failed: {result}")
        return 1

    count = ctypes.c_uint32()
    vk.vkEnumeratePhysicalDevices(instance, ctypes.byref(count), None)
    devices = (ctypes.c_void_p * count.value)()
    vk.vkEnumeratePhysicalDevices(instance, ctypes.byref(count), devices)
    for device in devices:
        props = ctypes.create_string_buffer(4096)
        vk.vkGetPhysicalDeviceProperties(ctypes.c_void_p(device), props)
        raw = props.raw
        vendor = int.from_bytes(raw[OFFSET_VENDOR:OFFSET_VENDOR + 4], "little")
        device_type = int.from_bytes(raw[OFFSET_TYPE:OFFSET_TYPE + 4], "little")
        name = raw[OFFSET_NAME:OFFSET_NAME + NAME_SIZE].split(b"\0", 1)[0].decode()
        print(f"{name} (vendor 0x{vendor:04x}, type {device_type})")
    vk.vkDestroyInstance(instance, None)
    return 0


if __name__ == "__main__":
    sys.exit(main())
