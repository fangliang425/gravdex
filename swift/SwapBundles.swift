// Exchange two directories on the same volume without an absent-destination window.
import Darwin
guard CommandLine.arguments.count == 3 else { exit(2) }
if renameatx_np(AT_FDCWD, CommandLine.arguments[1], AT_FDCWD, CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
    perror("renameatx_np")
    exit(1)
}
