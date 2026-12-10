import Foundation
import Darwin
import CoolMacCore
import CoolMacHardware

let helperEncoder = JSONEncoder()
let helperDecoder = JSONDecoder()

func encodeLine<T: Encodable>(_ value: T) throws -> Data {
    var data = try JSONEncoder().encode(value)
    data.append(10)
    return data
}

func assertRootPath(_ path: String, executable: Bool = false) throws {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_uid == 0, info.st_nlink == 1,
          info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_mode & 0o022 == 0,
          !executable || info.st_mode & 0o111 != 0 else {
        throw HardwareError("安装权限或文件类型不安全：\(path)")
    }
}

func verifyInstalledHelper() throws {
    if let reason = try ExecutableIdentity.verifyRunningRootExecutable(expectedPath: Product.helperPath) {
        throw HardwareError(reason)
    }
    try assertRootPath(Product.helperPath, executable: true)
    try assertRootPath(Product.manifestPath)
    for path in ["/Library/PrivilegedHelperTools", "/Library/Application Support/CoolMac"] {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_mode & 0o022 == 0 else {
            throw HardwareError("安装父目录权限不安全：\(path)")
        }
    }
}

/// Traverses the update cache directory chain component-by-component with
/// `openat(O_DIRECTORY | O_NOFOLLOW)` and atomically creates `<identifier>.log`
/// without following symlinks or exposing a path-based `chmod` TOCTOU window.
func openSafeInstallLog(identifier: String) throws -> Int32 {
    let directoryPath = Product.updateCacheDirectoryAbsolute
    guard directoryPath.hasPrefix("/Users/") else {
        throw HardwareError("更新日志目录路径无效：\(directoryPath)")
    }
    let components = directoryPath.split(separator: "/").map(String.init)
    var dirFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard dirFD >= 0 else { throw HardwareError("无法打开根目录进行安全路径校验") }
    defer { if dirFD >= 0 { close(dirFD) } }

    for (index, component) in components.enumerated() {
        let nextFD = component.withCString { name in
            openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard nextFD >= 0 else {
            throw HardwareError("更新缓存目录不存在或包含符号链接：\(component)")
        }
        close(dirFD)
        dirFD = nextFD
        var info = stat()
        guard fstat(dirFD, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              (info.st_mode & 0o022) == 0 else {
            throw HardwareError("更新缓存目录权限不安全：\(component)")
        }
        if index == 0 {
            guard info.st_uid == 0 else { throw HardwareError("/Users 目录属主异常") }
        } else if index == components.count - 1 {
            guard info.st_uid == Product.authorizedUID else {
                throw HardwareError("更新缓存目录不属于授权桌面用户")
            }
        } else {
            guard info.st_uid == 0 || info.st_uid == Product.authorizedUID else {
                throw HardwareError("更新缓存父目录属主不受信任：\(component)")
            }
        }
    }

    let fileName = identifier + ".log"
    _ = fileName.withCString { unlinkat(dirFD, $0, 0) }
    let logFD = fileName.withCString { name in
        openat(dirFD, name, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    }
    guard logFD >= 0 else {
        throw HardwareError("无法安全创建更新日志文件（errno \(errno)）")
    }
    var fileInfo = stat()
    guard fstat(logFD, &fileInfo) == 0,
          (fileInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
          fileInfo.st_nlink == 1,
          fileInfo.st_uid == 0,
          fchmod(logFD, 0o644) == 0 else {
        close(logFD)
        _ = fileName.withCString { unlinkat(dirFD, $0, 0) }
        throw HardwareError("更新日志文件校验或授权可读失败")
    }
    return logFD
}

func createStateDirectory() throws {
    let path = Product.stateDirectory
    var info = stat()
    if lstat(path, &info) != 0 {
        guard errno == ENOENT, mkdir(path, 0o700) == 0 else { throw HardwareError("无法建立恢复状态目录") }
    }
    guard lstat(path, &info) == 0, info.st_uid == 0,
          info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_mode & 0o077 == 0 else {
        throw HardwareError("恢复目录权限不安全")
    }
}

func statePath(_ name: String) -> String { Product.stateDirectory + "/" + name }

func putState(_ name: String, text: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: statePath(name)), options: .atomic)
    guard chmod(statePath(name), 0o600) == 0 else { throw HardwareError("无法保护恢复状态权限") }
}

func removeState(_ name: String) throws {
    let path = statePath(name)
    if unlink(path) != 0 && errno != ENOENT { throw HardwareError("无法清除状态：\(name)") }
}

func hasState(_ name: String) -> Bool { FileManager.default.fileExists(atPath: statePath(name)) }

final class LineBuffer {
    private var data = Data()
    func append(_ chunk: Data) throws -> [Data] {
        data.append(chunk)
        guard data.count <= 131072 else { throw HardwareError("内部消息超出大小限制") }
        var lines: [Data] = []
        while let newline = data.firstIndex(of: 10) {
            let line = data.prefix(upTo: newline)
            guard line.count <= 65536 else { throw HardwareError("内部消息超出大小限制") }
            if !line.isEmpty { lines.append(Data(line)) }
            data.removeSubrange(...newline)
        }
        return lines
    }
}
