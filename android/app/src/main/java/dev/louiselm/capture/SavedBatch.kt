package dev.louiselm.capture

import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.util.UUID

/**
 * Call only under the owning store lock. Moves ciphertext on the same filesystem.
 * .restoring always moves toward live files. Renaming that directory to .deleted
 * commits the entire deletion. The inverse rename commits Undo. No expiry task
 * ever writes a live file. The random ticket belongs only to this store instance.
 */
internal class SavedBatch(private val root: File, private val destination: (String) -> File) {
    private val restoring = File(root, ".restoring")
    private val deleted = File(root, ".deleted")
    private var ticket: String? = null
    private var expected = emptyMap<String, Long>()
    val sizes get() = expected.values

    private fun entries(dir: File): List<File> {
        if (Files.isSymbolicLink(dir.toPath())) throw IOException("invalid recovery directory")
        if (!dir.exists()) return emptyList()
        return dir.listFiles()?.toList() ?: throw IOException("cannot read recovery files")
    }

    private fun move(from: File, to: File) {
        if (Files.isSymbolicLink(from.toPath()) || !from.isFile ||
            Files.exists(to.toPath(), LinkOption.NOFOLLOW_LINKS)) throw IOException("saved item changed")
        Files.move(from.toPath(), to.toPath(), StandardCopyOption.ATOMIC_MOVE)
    }

    fun recover(beforeRestore: (File) -> Unit = {}, voiceCleanup: ((String) -> Unit)? = null) {
        for (file in entries(restoring)) {
            if (file.name.startsWith(".ticket-")) {
                Files.delete(file.toPath())
                continue
            }
            val live = destination(file.name)
            beforeRestore(live)
            move(file, live)
            syncPendingDirectory(requireNotNull(live.parentFile))
        }
        if (Files.deleteIfExists(restoring.toPath())) syncPendingDirectory(root)
        // No Activity can hold an Undo right from an earlier process.
        if (voiceCleanup != null) purge(voiceCleanup)
        else if (deleted.exists() && entries(deleted).none { it.name.startsWith(processPrefix) }) purge()
    }

    fun delete(names: List<String>, permitted: () -> Boolean, beforeCommit: () -> Unit = {}): Boolean {
        if (names.isEmpty() || names.distinct().size != names.size || !permitted()) return false
        purge()
        Files.createDirectory(restoring.toPath())
        val owner = processPrefix + UUID.randomUUID()
        Files.createFile(File(restoring, owner).toPath())
        val files = names.map(destination)
        for ((index, file) in files.withIndex()) move(file, File(restoring, names[index]))
        beforeCommit()
        files.mapNotNull { it.parentFile }.distinct().forEach(::syncPendingDirectory)
        syncPendingDirectory(restoring)
        if (!permitted()) return false
        Files.move(restoring.toPath(), deleted.toPath(), StandardCopyOption.ATOMIC_MOVE)
        syncPendingDirectory(root)
        expected = names.associateWith { File(deleted, it).length() }
        ticket = owner
        return true
    }

    fun undo(permitted: () -> Boolean, beforeRestore: (File) -> Unit = {}): Boolean {
        val owner = ticket ?: return false
        val files = entries(deleted)
        if (files.none { it.name == owner } || files.size != expected.size + 1) return false
        for (file in files.filter { it.name != owner }) {
            if (Files.isSymbolicLink(file.toPath()) || !file.isFile || expected[file.name] != file.length() ||
                Files.exists(destination(file.name).toPath(), LinkOption.NOFOLLOW_LINKS)) return false
        }
        if (!permitted()) return false
        Files.move(deleted.toPath(), restoring.toPath(), StandardCopyOption.ATOMIC_MOVE)
        syncPendingDirectory(root)
        ticket = null
        expected = emptyMap()
        recover(beforeRestore)
        return true
    }

    fun forget() {
        val owner = ticket ?: return
        if (entries(deleted).any { it.name == owner }) purge()
        ticket = null
        expected = emptyMap()
    }

    fun purge(beforeDelete: (String) -> Unit = {}) {
        val files = entries(deleted)
        // Invalidate the ticket before removing any part of a group.
        for (file in files.filter { it.name.startsWith(".ticket-") }) Files.delete(file.toPath())
        for (file in files.filterNot { it.name.startsWith(".ticket-") }) {
            beforeDelete(file.name)
            Files.delete(file.toPath())
        }
        if (Files.deleteIfExists(deleted.toPath())) syncPendingDirectory(root)
        ticket = null
        expected = emptyMap()
    }

    private companion object {
        val processPrefix = ".ticket-${UUID.randomUUID()}-"
    }
}
