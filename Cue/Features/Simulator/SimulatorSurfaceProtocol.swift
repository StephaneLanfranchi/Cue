import Foundation
import IOSurface

@objc(CueFrameSource) protocol FrameSource {
    func start(_ device: String)
}

@objc(CueFrameClient) protocol FrameClient {
    func mount(_ surface: IOSurface?, orientation: Int32)
    func rendered()
    func ended()
}
