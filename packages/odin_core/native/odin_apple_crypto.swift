import CryptoKit
import Foundation

/// Audited Apple CryptoKit AES-256-GCM bridge for `odin_crypto.c`.
///
/// Supports in-place encryption (`out == plain`, capacity >= plainLen + 16)
/// and in-place decryption (`plainOut == ctAndTag`), wiping `plainOut` on tag
/// mismatch. Runs on Apple Silicon / x86_64 hardware AES-GCM via CryptoKit.
@_cdecl("odin_apple_aes256_gcm_seal")
public func odinAppleAes256GcmSeal(
  _ keyPtr: UnsafePointer<UInt8>?,
  _ noncePtr: UnsafePointer<UInt8>?,
  _ plainPtr: UnsafePointer<UInt8>?,
  _ plainLen: Int,
  _ outPtr: UnsafeMutablePointer<UInt8>?
) -> Int32 {
  guard let keyPtr, let noncePtr, let outPtr, plainLen >= 0 else { return -1 }
  if plainLen > 0 && plainPtr == nil { return -1 }
  do {
    let key = SymmetricKey(data: UnsafeBufferPointer(start: keyPtr, count: 32))
    let nonce = try AES.GCM.Nonce(data: UnsafeBufferPointer(start: noncePtr, count: 12))
    let plain =
      plainLen > 0
      ? UnsafeBufferPointer(start: plainPtr!, count: plainLen)
      : UnsafeBufferPointer<UInt8>(start: nil, count: 0)
    let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce)
    if plainLen > 0 {
      sealed.ciphertext.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
          memcpy(outPtr, base, plainLen)
        }
      }
    }
    sealed.tag.withUnsafeBytes { raw in
      if let base = raw.baseAddress {
        memcpy(outPtr.advanced(by: plainLen), base, 16)
      }
    }
    return 0
  } catch {
    return -2
  }
}

@_cdecl("odin_apple_aes256_gcm_open")
public func odinAppleAes256GcmOpen(
  _ keyPtr: UnsafePointer<UInt8>?,
  _ noncePtr: UnsafePointer<UInt8>?,
  _ ctAndTagPtr: UnsafePointer<UInt8>?,
  _ ctLen: Int,
  _ plainOutPtr: UnsafeMutablePointer<UInt8>?
) -> Int32 {
  guard let keyPtr, let noncePtr, let ctAndTagPtr, ctLen >= 16 else { return -1 }
  let plainLen = ctLen - 16
  if plainLen > 0 && plainOutPtr == nil { return -1 }
  do {
    let key = SymmetricKey(data: UnsafeBufferPointer(start: keyPtr, count: 32))
    let nonce = try AES.GCM.Nonce(data: UnsafeBufferPointer(start: noncePtr, count: 12))
    let ct =
      plainLen > 0
      ? UnsafeBufferPointer(start: ctAndTagPtr, count: plainLen)
      : UnsafeBufferPointer<UInt8>(start: nil, count: 0)
    let tag = UnsafeBufferPointer(start: ctAndTagPtr.advanced(by: plainLen), count: 16)
    let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
    let plain = try AES.GCM.open(box, using: key)
    if plainLen > 0, let plainOutPtr {
      plain.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
          memcpy(plainOutPtr, base, plainLen)
        }
      }
    }
    return 0
  } catch {
    if plainLen > 0, let plainOutPtr {
      memset(plainOutPtr, 0, plainLen)
    }
    return -2
  }
}
