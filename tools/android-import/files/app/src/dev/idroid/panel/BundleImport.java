// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import android.content.ContentResolver;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.provider.DocumentsContract;
import android.provider.DocumentsContract.Document;
import android.provider.OpenableColumns;

import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

final class BundleImport {
    private static final String MARKER = ".prewarmed-import";
    private static final String STAGE = ".prewarmed-staging";
    private final Context context;
    private final ContentResolver resolver;
    private final List<Uri> documents;
    private final Uri folder;
    private volatile Process process;
    private volatile boolean stopped;

    BundleImport(Context context, List<Uri> documents, Uri folder) {
        this.context = context.getApplicationContext();
        resolver = context.getContentResolver();
        this.documents = documents;
        this.folder = folder;
    }

    static String displayName(ContentResolver resolver, Uri uri) {
        try (Cursor c = resolver.query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            return c != null && c.moveToFirst() ? c.getString(0) : null;
        }
    }

    static boolean available(Context c) {
        return Device.current(c) == Device.PHONE
                && !Files.exists(new File(Device.PHONE.home(c), "root").toPath(), LinkOption.NOFOLLOW_LINKS);
    }

    static boolean imported(Context c) {
        return Device.current(c) == Device.PHONE && new File(Kernel.home(c), "root/" + MARKER).isFile();
    }

    static boolean clearReady(Context c) {
        File marker = new File(Kernel.home(c), "root/" + MARKER);
        return !marker.exists() || marker.delete();
    }

    void stop() {
        stopped = true;
        Process p = process;
        if (p != null) p.destroyForcibly();
    }

    private InputStream open(Uri uri, String name) throws IOException {
        try {
            InputStream in = resolver.openInputStream(uri);
            if (in != null) return in;
        } catch (IOException | SecurityException e) {
            throw new IOException("Could not open " + name + ". Select the downloaded file again.", e);
        }
        throw new IOException("Could not open " + name + ". Select the downloaded file again.");
    }

    private ArrayList<BundleSelection.File<Uri>> parts() throws IOException {
        BundleSelection<Uri> selection = new BundleSelection<>();
        if (folder == null) {
            for (Uri document : documents) selection.add(document, displayName(resolver, document), false);
        } else {
            Uri children = DocumentsContract.buildChildDocumentsUriUsingTree(folder,
                    DocumentsContract.getTreeDocumentId(folder));
            try (Cursor c = resolver.query(children, new String[]{Document.COLUMN_DOCUMENT_ID,
                    Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE}, null, null, null)) {
                if (c == null) throw new IOException("Could not list the bundle folder");
                while (c.moveToNext()) {
                    if (Document.MIME_TYPE_DIR.equals(c.getString(2))) continue;
                    Uri uri = DocumentsContract.buildDocumentUriUsingTree(folder, c.getString(0));
                    selection.add(uri, c.getString(1), true);
                }
            }
        }
        ArrayList<BundleSelection.File<Uri>> result = selection.ordered();
        Uri sums = selection.checksums;
        // SHA256SUMS.txt in our split releases contains checksums for the chunks.
        if (sums != null && !BundleSelection.isChunk(result.get(0).name))
            sums = null;
        if (sums != null) {
            Map<String, String> hashes = new HashMap<>();
            try (InputStream in = open(sums, BundleSelection.CHECKSUMS)) {
                byte[] bytes = new byte[128 * 1024 + 1];
                int n = 0;
                while (n < bytes.length) {
                    int count = in.read(bytes, n, bytes.length - n);
                    if (count < 0) break;
                    n += count;
                }
                if (n == bytes.length) throw new IOException("SHA256SUMS.txt is too large");
                for (String line : new String(bytes, 0, n, StandardCharsets.US_ASCII).split("\\r?\\n")) {
                    if (!line.matches("[0-9a-fA-F]{64} [ *].+"))
                        throw new IOException("Invalid SHA256SUMS.txt");
                    if (hashes.put(line.substring(66), line.substring(0, 64).toLowerCase(Locale.ROOT)) != null)
                        throw new IOException("Duplicate checksum entry");
                }
            }
            BundleSelection.applyChecksums(result, hashes);
        }
        return result;
    }

    private static MessageDigest digest() {
        try { return MessageDigest.getInstance("SHA-256"); }
        catch (NoSuchAlgorithmException e) { throw new AssertionError(e); }
    }

    private byte[] stream(ArrayList<BundleSelection.File<Uri>> parts, File stage) throws IOException, InterruptedException {
        if (stopped) throw new IOException("Import cancelled");
        Device d = Device.PHONE;
        ArrayList<String> cmd = new ArrayList<>(Arrays.asList(
                context.getApplicationInfo().nativeLibraryDir + "/libfwprep.so", "import-bundle",
                "-version", d.version, "-build", d.build));
        if (stage != null) cmd.addAll(Arrays.asList("-stage", stage.getPath()));
        Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
        process = p;
        MessageDigest whole = digest();
        IOException streamError = null;
        IOException inputError = null;
        try {
            if (stopped) p.destroyForcibly();
            try (OutputStream out = p.getOutputStream()) {
                byte[] buf = new byte[256 * 1024];
                for (BundleSelection.File<Uri> part : parts) {
                    MessageDigest chunk = digest();
                    InputStream input;
                    try {
                        input = open(part.source, part.name);
                    } catch (IOException e) {
                        inputError = e;
                        throw e;
                    }
                    try (InputStream in = input) {
                        for (;;) {
                            int n;
                            try {
                                n = in.read(buf);
                            } catch (IOException e) {
                                inputError = new IOException("Could not read " + part.name
                                        + ". Check that the download finished.", e);
                                throw inputError;
                            }
                            if (n == -1) break;
                            if (stopped) throw new IOException("Import cancelled");
                            if (part.hash != null) chunk.update(buf, 0, n);
                            whole.update(buf, 0, n);
                            out.write(buf, 0, n);
                        }
                    }
                    if (part.hash != null) {
                        StringBuilder hex = new StringBuilder(64);
                        for (byte b : chunk.digest()) hex.append(String.format(Locale.ROOT, "%02x", b & 255));
                        if (!part.hash.contentEquals(hex)) {
                            inputError = new IOException("Checksum mismatch: " + part.name
                                    + ". Download this part again from the same bundle.");
                            throw inputError;
                        }
                    }
                }
            } catch (IOException e) {
                streamError = e;
            }
            String detail = null;
            try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
                for (String line; (line = r.readLine()) != null; )
                    if (line.startsWith("error ")) detail = line.substring(6);
                    else if (line.startsWith("fwprep: ") && detail == null) detail = line.substring(8);
            }
            int exit = p.waitFor();
            if (inputError != null) throw inputError;
            if (exit != 0) {
                boolean split = BundleSelection.isChunk(parts.get(0).name);
                if (split && detail != null && (detail.endsWith("EOF") || detail.contains("missing tar end marker"))) {
                    String last = parts.get(parts.size() - 1).name;
                    detail = "The archive ended early at or before " + last
                            + ". Select every part listed in SHA256SUMS.txt and check that each finished downloading.";
                }
                String step = stage == null ? "Verification failed" : "Extraction failed";
                if (detail == null) detail = "the archive helper exited (code " + exit + ")";
                throw new IOException(step + ": " + detail, streamError);
            }
            if (streamError != null) throw streamError;
            return whole.digest();
        } finally {
            if (p.isAlive()) {
                p.destroyForcibly();
                p.waitFor();
            }
            process = null;
        }
    }

    void run() throws IOException, InterruptedException {
        File home = Device.PHONE.home(context);
        File stage = new File(home, STAGE);
        File root = new File(home, "root");
        if (!available(context)) throw new IOException("iPhone 14 firmware already exists");
        if (!FirmwareInstall.deleteTree(stage)) throw new IOException("Could not clear the interrupted import");
        ArrayList<BundleSelection.File<Uri>> parts = parts();
        byte[] verified = stream(parts, null);
        if (!stage.mkdir()) throw new IOException("Could not create import staging directory");
        try {
            if (!MessageDigest.isEqual(verified, stream(parts, stage)))
                throw new IOException("The bundle changed after verification");
            File image = new File(stage, "rootfs");
            if (!new File(image, MARKER).createNewFile()) throw new IOException("Invalid setup marker");
            synchronized (Kernel.class) {
                if (stopped || !available(context)) throw new IOException("Import cancelled or setup changed");
                Files.move(image.toPath(), root.toPath());
                // The pending Start marker keeps Setup.needed true even after recording DONE.
                Setup.markDone(context);
            }
        } finally {
            FirmwareInstall.deleteTree(stage);
        }
    }
}
