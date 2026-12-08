#if DEBUG && canImport(UIKit)
  import RoostDomain
  import RoostLive
  import Foundation
  import RoostShare
  import RoostMedia
  import RoostPlatform
  import UIKit
  import ImageIO
  import UniformTypeIdentifiers
  enum DevelopmentShareSeeds {
    #if DEBUG
      /// Leaves one share in the test inbox the way the extension does: a text, a web link and
      /// an image, committed whole. Each launch with the flag leaves another.
      static func plantSyntheticShare(
        in inbox: ShareInbox, heic: Bool = false, gif: Bool = false, video: Bool = false,
        photoVideo: Bool = false
      ) {
        guard
          let image = Data(
            base64Encoded:
              "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
          ),
          let staging = try? inbox.stage()
        else { return }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(
          "roost-synthetic-share-\(staging.id.uuidString)."
            + (video ? "mp4" : gif ? "gif" : heic ? "heic" : "png"))
        defer { try? FileManager.default.removeItem(at: source) }
        do {
          if video {
            // Project-generated H.264/AAC test clip, identical to CandidatePreparation/video.mp4.
            let encoded = """
              AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAA8dtZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gy
              NjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAt
              IGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBh
              bmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3Jhbmdl
              PTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21h
              X3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9
              MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJf
              YWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRf
              bWluPTQgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAg
              cWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAgZYiEABL//ujJ
              /MspLmdQrkeXSKdpxzCPR0j/rkHZk/EAAAAJQZojbEEP/qqW3gIATGF2YzYxLjE5LjEwMQACMEAOAAAACEGeQXiCPwxZARggBwEY
              IAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAAIAZ5iakEPD0gBGCAHARggBwEYIAcBGCAHARggBwEYIAcB
              GCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAH
              ARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAaCbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAA
              AAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAA
              AqB0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAA
              AAAAAAAAAAAAAABAAAAAAEAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAgAAABAAAAAAIYbWRpYQAAACBtZGhk
              AAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABw21p
              bmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAYNzdGJsAAAAv3N0c2QA
              AAAAAAAAAQAAAK9hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAIABIAAAASAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAA
              AAAAAAAAAAAAAAAAAAAAGP//AAAANWF2Y0MBZAAK/+EAGGdkAAqs2URbARAAAAMAEAAAAwCA8SJZYAEABmjr48siwP34+AAAAAAQ
              cGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAAX0AAAF9AAAAAYc3R0cwAAAAAAAAABAAAABAAAEAAAAAAUc3RzcwAAAAAAAAABAAAA
              AQAAAChjdHRzAAAAAAAAAAMAAAABAAAgAAAAAAEAAEAAAAAAAgAAEAAAAAAoc3RzYwAAAAAAAAACAAAAAQAAAAIAAAABAAAAAgAA
              AAEAAAABAAAAJHN0c3oAAAAAAAAAAAAAAAQAAALVAAAADQAAAAwAAAAMAAAAHHN0Y28AAAAAAAAAAwAAADAAAAMnAAADXwAAAw10
              cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAACAAAAAAAAA+gAAAAAAAAAAAAAAAEBAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAA
              AAAAAAAAAABAAAAAAAAAAAAAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAEAAABAAAAAAKFbWRpYQAAACBtZGhkAAAA
              AAAAAAAAAAAAAACsRAAAsERVxAAAAAAALWhkbHIAAAAAAAAAAHNvdW4AAAAAAAAAAAAAAABTb3VuZEhhbmRsZXIAAAACMG1pbmYA
              AAAQc21oZAAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAB9HN0YmwAAAB+c3RzZAAAAAAAAAAB
              AAAAbm1wNGEAAAAAAAAAAQAAAAAAAAAAAAEAEAAAAACsRAAAAAAANmVzZHMAAAAAA4CAgCUAAgAEgICAF0AVAAAAAAENiAAABgQF
              gICABRIIVuUABoCAgAECAAAAFGJ0cnQAAAAAAAENiAAABgQAAAAgc3R0cwAAAAAAAAACAAAALAAABAAAAAABAAAARAAAADRzdHNj
              AAAAAAAAAAMAAAABAAAAAQAAAAEAAAACAAAACwAAAAEAAAADAAAAIQAAAAEAAADIc3RzegAAAAAAAAAAAAAALQAAABUAAAAEAAAA
              BAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAA
              AAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQA
              AAAEAAAABAAAAAQAAAAEAAAABAAAABxzdGNvAAAAAAAAAAMAAAMSAAADMwAAA2sAAAAac2dwZAEAAAByb2xsAAAAAgAAAAH//wAA
              ABxzYmdwAAAAAHJvbGwAAAABAAAALQAAAAEAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAA
              AAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAz
              """
            guard let bytes = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
              throw VideoPreparationError.unreadableSource
            }
            try bytes.write(to: source)
          } else if gif {
            guard
              let destination = CGImageDestinationCreateWithURL(
                source as CFURL, UTType.gif.identifier as CFString, 2, nil)
            else { throw PhotoPreparationError.unreadableImage }
            CGImageDestinationSetProperties(
              destination,
              [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            for color in [UIColor.systemBlue, .systemGreen] {
              let frame = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image {
                color.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
              }
              guard let pixels = frame.cgImage else { throw PhotoPreparationError.unreadableImage }
              CGImageDestinationAddImage(
                destination, pixels,
                [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.25]]
                  as CFDictionary)
            }
            guard CGImageDestinationFinalize(destination) else {
              throw PhotoPreparationError.unreadableImage
            }
          } else if heic {
            let pixels = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 32)).image {
              UIColor.systemBlue.setFill()
              $0.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
            }
            guard let cgImage = pixels.cgImage,
              let destination = CGImageDestinationCreateWithURL(
                source as CFURL, UTType.heic.identifier as CFString, 1, nil)
            else { throw PhotoPreparationError.unreadableImage }
            CGImageDestinationAddImage(destination, cgImage, nil)
            guard CGImageDestinationFinalize(destination) else {
              throw PhotoPreparationError.unreadableImage
            }
          } else {
            try image.write(to: source)
          }
          let attachment = try inbox.copy(
            source,
            typeIdentifier: video
              ? UTType.mpeg4Movie.identifier
              : gif
                ? UTType.gif.identifier : heic ? UTType.heic.identifier : UTType.png.identifier,
            index: 0, into: staging)
          var imported = [attachment]
          if photoVideo {
            guard video, !gif, !heic else { throw PublishingError.unavailable }
            let photo = source.appendingPathExtension("png")
            defer { try? FileManager.default.removeItem(at: photo) }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let pixels = UIGraphicsImageRenderer(
              size: CGSize(width: 128, height: 80), format: format
            ).pngData { context in
              UIColor.systemRed.setFill()
              context.fill(CGRect(x: 0, y: 0, width: 64, height: 80))
              UIColor.systemBlue.setFill()
              context.fill(CGRect(x: 64, y: 0, width: 64, height: 80))
            }
            try pixels.write(to: photo)
            imported.append(
              try inbox.copy(photo, typeIdentifier: UTType.png.identifier, index: 1, into: staging))
          }
          try inbox.commit(
            staging, text: "Synthetic shared text", link: URL(string: "https://example.com/shared"),
            attachments: imported)
        } catch {
          inbox.discard(staging)
        }
      }
    #endif

  }
#endif
