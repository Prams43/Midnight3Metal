#include <TargetConditionals.h>
#if TARGET_OS_IPHONE

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <mutex>

#include "core/input.h"
#include "core/log.h"

namespace input {

namespace {

std::mutex g_gc_lock;
GCController* g_gc_slots[4] = {nil, nil, nil, nil};
Pad g_gc_pads[4] = {};
std::atomic<bool> g_gc_initialized{false};
std::atomic<bool> g_gc_any_connected{false};
dispatch_queue_t g_gc_queue = nil;

uint8_t FloatToAnalogByte(float v) {
    v = std::clamp(v, 0.0f, 1.0f);
    return static_cast<uint8_t>(std::lround(v * 255.0f));
}

int16_t FloatToAxis(float v) {
    v = std::clamp(v, -1.0f, 1.0f);
    // Small deadzone prevents stick drift on worn DualShock 4 / Xbox thumbsticks.
    if (std::fabs(v) < 0.06f) return 0;
    return static_cast<int16_t>(v < 0.0f ? v * 32768.0f : v * 32767.0f);
}

void SnapshotGamepad(GCExtendedGamepad* gp, Pad& p) {
    p = Pad{};
    if (!gp) return;
    p.connected = true;

    const bool dpad_up = gp.dpad.up.pressed;
    const bool dpad_down = gp.dpad.down.pressed;
    const bool dpad_left = gp.dpad.left.pressed;
    const bool dpad_right = gp.dpad.right.pressed;
    const bool start = gp.buttonMenu.pressed;
    bool back = (gp.buttonOptions != nil && gp.buttonOptions.pressed);
    if (@available(iOS 14.0, *)) {
        if ([gp isKindOfClass:[GCDualShockGamepad class]]) {
            GCDualShockGamepad* ds4 = static_cast<GCDualShockGamepad*>(gp);
            if (ds4.touchpadButton != nil && ds4.touchpadButton.pressed) back = true;
        }
    }
    if (@available(iOS 14.5, *)) {
        if ([gp isKindOfClass:[GCDualSenseGamepad class]]) {
            GCDualSenseGamepad* ds5 = static_cast<GCDualSenseGamepad*>(gp);
            if (ds5.touchpadButton != nil && ds5.touchpadButton.pressed) back = true;
        }
    }
    const bool l3 = (gp.leftThumbstickButton != nil && gp.leftThumbstickButton.pressed);
    const bool r3 = (gp.rightThumbstickButton != nil && gp.rightThumbstickButton.pressed);

    p.buttons |= uint16_t(dpad_up ? 1 : 0) << 0;
    p.buttons |= uint16_t(dpad_down ? 1 : 0) << 1;
    p.buttons |= uint16_t(dpad_left ? 1 : 0) << 2;
    p.buttons |= uint16_t(dpad_right ? 1 : 0) << 3;
    p.buttons |= uint16_t(start ? 1 : 0) << 4;
    p.buttons |= uint16_t(back ? 1 : 0) << 5;
    p.buttons |= uint16_t(l3 ? 1 : 0) << 6;
    p.buttons |= uint16_t(r3 ? 1 : 0) << 7;

    // Xbox original layout: A, B, X, Y, Black (R1), White (L1), LT (L2), RT (R2)
    p.analog[0] = gp.buttonA.pressed ? 0xFFu : FloatToAnalogByte(gp.buttonA.value);
    p.analog[1] = gp.buttonB.pressed ? 0xFFu : FloatToAnalogByte(gp.buttonB.value);
    p.analog[2] = gp.buttonX.pressed ? 0xFFu : FloatToAnalogByte(gp.buttonX.value);
    p.analog[3] = gp.buttonY.pressed ? 0xFFu : FloatToAnalogByte(gp.buttonY.value);
    p.analog[4] = gp.rightShoulder.pressed ? 0xFFu : FloatToAnalogByte(gp.rightShoulder.value);
    p.analog[5] = gp.leftShoulder.pressed ? 0xFFu : FloatToAnalogByte(gp.leftShoulder.value);
    p.analog[6] = FloatToAnalogByte(gp.leftTrigger.value);
    p.analog[7] = FloatToAnalogByte(gp.rightTrigger.value);

    // GameController thumbstick +Y is already up, matching Xbox Pad.ly / Pad.ry.
    p.lx = FloatToAxis(gp.leftThumbstick.xAxis.value);
    p.ly = FloatToAxis(gp.leftThumbstick.yAxis.value);
    p.rx = FloatToAxis(gp.rightThumbstick.xAxis.value);
    p.ry = FloatToAxis(gp.rightThumbstick.yAxis.value);
}

void UpdateConnectedFlagLocked() {
    bool any = false;
    for (int i = 0; i < 4; ++i) {
        if (g_gc_slots[i] != nil) {
            any = true;
            break;
        }
    }
    g_gc_any_connected.store(any, std::memory_order_relaxed);
}

void AttachController(GCController* ctrl) {
    if (!ctrl || !ctrl.extendedGamepad) return;

    int assigned = -1;
    {
        std::lock_guard<std::mutex> lock(g_gc_lock);
        for (int i = 0; i < 4; ++i) {
            if (g_gc_slots[i] == ctrl) return;
        }
        for (int i = 0; i < 4; ++i) {
            if (g_gc_slots[i] == nil) {
                g_gc_slots[i] = ctrl;
                assigned = i;
                SnapshotGamepad(ctrl.extendedGamepad, g_gc_pads[i]);
                break;
            }
        }
        UpdateConnectedFlagLocked();
    }
    if (assigned < 0) return;

    ctrl.playerIndex = static_cast<GCControllerPlayerIndex>(assigned);
    if (g_gc_queue) ctrl.handlerQueue = g_gc_queue;
    ctrl.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad* gamepad, GCControllerElement* element) {
        (void)element;
        std::lock_guard<std::mutex> lock(g_gc_lock);
        if (g_gc_slots[assigned] != nil && g_gc_slots[assigned].extendedGamepad == gamepad) {
            SnapshotGamepad(gamepad, g_gc_pads[assigned]);
        }
    };

    const char* name = ctrl.vendorName ? [ctrl.vendorName UTF8String] : "Gamepad";
    LOGR("input: iOS physical controller %d connected: %s", assigned + 1, name);
}

void DetachController(GCController* ctrl) {
    if (!ctrl) return;
    int removed = -1;
    {
        std::lock_guard<std::mutex> lock(g_gc_lock);
        for (int i = 0; i < 4; ++i) {
            if (g_gc_slots[i] == ctrl) {
                g_gc_slots[i] = nil;
                g_gc_pads[i] = Pad{};
                removed = i;
                break;
            }
        }
        UpdateConnectedFlagLocked();
    }
    if (removed >= 0) {
        if (ctrl.extendedGamepad) ctrl.extendedGamepad.valueChangedHandler = nil;
        const char* name = ctrl.vendorName ? [ctrl.vendorName UTF8String] : "Gamepad";
        LOGR("input: iOS physical controller %d disconnected: %s", removed + 1, name);
    }
}

}  // namespace

void InitIosGamepads() {
    if (g_gc_initialized.exchange(true, std::memory_order_acq_rel)) return;

    g_gc_queue = dispatch_queue_create("com.mc3remix.ios.gamepad", DISPATCH_QUEUE_SERIAL);

    NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:GCControllerDidConnectNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        GCController* ctrl = static_cast<GCController*>(note.object);
        AttachController(ctrl);
    }];
    [nc addObserverForName:GCControllerDidDisconnectNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        GCController* ctrl = static_cast<GCController*>(note.object);
        DetachController(ctrl);
    }];

    for (GCController* ctrl in [GCController controllers]) {
        AttachController(ctrl);
    }
    LOGR("input: iOS GameController.framework initialized (%lu controller(s) active)",
         static_cast<unsigned long>([GCController controllers].count));
}

bool PollIosGamepad(int port, Pad& out) {
    if (port < 0 || port >= 4) return false;
    std::lock_guard<std::mutex> lock(g_gc_lock);
    if (g_gc_slots[port] == nil) return false;
    out = g_gc_pads[port];
    return true;
}

bool HasIosGamepad() {
    return g_gc_any_connected.load(std::memory_order_relaxed);
}

}  // namespace input

#endif  // TARGET_OS_IPHONE
