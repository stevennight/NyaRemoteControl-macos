import Foundation
import GameController
import NyaMacCore

/// Maps USB / Bluetooth macOS `GCController` state to `nya.v1.Gamepad` (XInput layout).
final class GamepadManager {
    private let session: NyaSessionClient
    private var observers: [NSObjectProtocol] = []

    init(session: NyaSessionClient) {
        self.session = session
    }

    func start() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.attach(c) }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.session.sendGamepad(index: 0, connected: false, buttons: 0, leftTrigger: 0, rightTrigger: 0, lx: 0, ly: 0, rx: 0, ry: 0)
        })
        for c in GCController.controllers() {
            attach(c)
        }
    }

    func stop() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
    }

    private func attach(_ controller: GCController) {
        guard let gp = controller.extendedGamepad else { return }
        gp.valueChangedHandler = { [weak self] pad, _ in
            guard let self else { return }
            var buttons: UInt32 = 0
            if pad.dpad.up.isPressed { buttons |= 0x0001 }
            if pad.dpad.down.isPressed { buttons |= 0x0002 }
            if pad.dpad.left.isPressed { buttons |= 0x0004 }
            if pad.dpad.right.isPressed { buttons |= 0x0008 }
            if pad.buttonMenu.isPressed { buttons |= 0x0010 }
            if pad.buttonOptions?.isPressed == true { buttons |= 0x0020 }
            if pad.leftThumbstickButton?.isPressed == true { buttons |= 0x0040 }
            if pad.rightThumbstickButton?.isPressed == true { buttons |= 0x0080 }
            if pad.leftShoulder.isPressed { buttons |= 0x0100 }
            if pad.rightShoulder.isPressed { buttons |= 0x0200 }
            if pad.buttonA.isPressed { buttons |= 0x1000 }
            if pad.buttonB.isPressed { buttons |= 0x2000 }
            if pad.buttonX.isPressed { buttons |= 0x4000 }
            if pad.buttonY.isPressed { buttons |= 0x8000 }

            self.session.sendGamepad(
                index: 0,
                connected: true,
                buttons: buttons,
                leftTrigger: UInt32(pad.leftTrigger.value * 255.0),
                rightTrigger: UInt32(pad.rightTrigger.value * 255.0),
                lx: Int32(pad.leftThumbstick.xAxis.value * 32767.0),
                ly: Int32(pad.leftThumbstick.yAxis.value * 32767.0),
                rx: Int32(pad.rightThumbstick.xAxis.value * 32767.0),
                ry: Int32(pad.rightThumbstick.yAxis.value * 32767.0)
            )
        }
    }
}
