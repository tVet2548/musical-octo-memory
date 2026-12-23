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
import java.util.Locale;
import java.util.Map;
import java.util.TreeMap;

final class BundleImport {
    static final String ARCHIVE = "idroid_a17_prewarmed.tar.zst";
    static final String PART = ARCHIVE + ".part";
    private static final String MARKER = ".prewarmed-import";
    private static final String STAGE = ".prewarmed-staging";
    private final Context context;
    private final ContentResolver resolver;
    private final Uri selected, folder;
    private volatile Process process;
    private volatile boolean stopped;

    BundleImport(Context context, Uri selected, Uri folder) {
        this.context = context.getApplicationContext();
        resolver = context.getContentResolver();
        this.selected = selected;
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

    private InputStream open(Uri uri) throws IOException {
        InputStream in = resolver.openInputStream(uri);
        if (in == null) throw new IOException("Could not open a bundle file");
        return in;
    }

    private static final class Part {
        final Uri uri;
        final String name;
        String hash;
        Part(Uri uri, String name) { this.uri = uri; this.name = name; }
    }

    private ArrayList<Part> parts() throws IOException {
        ArrayList<Part> result = new ArrayList<>();
        String name = displayName(resolver, selected);
        if (ARCHIVE.equals(name)) {
            result.add(new Part(selected, name));
            return result;
        }
        if (!((PART + "000").equals(name)) || folder == null
                || !selected.getAuthority().equals(folder.getAuthority())) {
            throw new IOException("Choose the archive or part000 and its containing folder");
        }
        Uri children = DocumentsContract.buildChildDocumentsUriUsingTree(folder,
                DocumentsContract.getTreeDocumentId(folder));
        TreeMap<Integer, Part> siblings = new TreeMap<>();
        Uri sums = null;
        try (Cursor c = resolver.query(children, new String[]{Document.COLUMN_DOCUMENT_ID,
                Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE}, null, null, null)) {
            if (c == null) throw new IOException("Could not list the bundle folder");
            while (c.moveToNext()) {
                String sibling = c.getString(1);
                if (sibling == null || Document.MIME_TYPE_DIR.equals(c.getString(2))) continue;
                Uri uri = DocumentsContract.buildDocumentUriUsingTree(folder, c.getString(0));
                if (sibling.equals("SHA256SUMS.txt")) {
                    if (sums != null) throw new IOException("Duplicate SHA256SUMS.txt");
                    sums = uri;
                } else if (sibling.startsWith(PART)) {
                    String suffix = sibling.substring(PART.length());
                    if (!suffix.matches("[0-9]{3}")) continue;
                    int i = Integer.parseInt(suffix);
                    if (i == 0 && !DocumentsContract.getDocumentId(selected).equals(c.getString(0)))
                        throw new IOException("Select the folder containing the chosen part000");
                    if (siblings.put(i, new Part(uri, sibling)) != null)
                        throw new IOException("Duplicate chunk " + sibling);
                }
            }
        }
        if (siblings.isEmpty()) throw new IOException("No bundle chunks in the selected folder");
        for (int i = 0; i < siblings.size(); i++) {
            Part part = siblings.get(i);
            if (part == null) throw new IOException(String.format(Locale.ROOT, "Missing chunk part%03d", i));
            result.add(part);
        }
        if (sums != null) {
            Map<String, String> hashes = new HashMap<>();
            try (InputStream in = open(sums)) {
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
            if (hashes.size() != result.size()) throw new IOException("Checksum manifest and chunk count differ");
            for (Part part : result) {
                part.hash = hashes.get(part.name);
                if (part.hash == null) throw new IOException("Missing checksum for " + part.name);
            }
        }
        return result;
    }

    private static MessageDigest digest() {
        try { return MessageDigest.getInstance("SHA-256"); }
        catch (NoSuchAlgorithmException e) { throw new AssertionError(e); }
    }

    private byte[] stream(ArrayList<Part> parts, File stage) throws IOException, InterruptedException {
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
        try {
            if (stopped) p.destroyForcibly();
            try (OutputStream out = p.getOutputStream()) {
                byte[] buf = new byte[256 * 1024];
                for (Part part : parts) {
                    MessageDigest chunk = digest();
                    try (InputStream in = open(part.uri)) {
                        for (int n; (n = in.read(buf)) != -1; ) {
                            if (stopped) throw new IOException("Import cancelled");
                            if (part.hash != null) chunk.update(buf, 0, n);
                            whole.update(buf, 0, n);
                            out.write(buf, 0, n);
                        }
                    }
                    if (part.hash != null) {
                        StringBuilder hex = new StringBuilder(64);
                        for (byte b : chunk.digest()) hex.append(String.format(Locale.ROOT, "%02x", b & 255));
                        if (!part.hash.contentEquals(hex)) throw new IOException("Checksum mismatch: " + part.name);
                    }
                }
            } catch (IOException e) {
                streamError = e;
            }
            String detail = null;
            try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
                for (String line; (line = r.readLine()) != null; )
                    if (line.startsWith("error ")) detail = line.substring(6);
            }
            if (p.waitFor() != 0) throw new IOException(detail == null ? "Could not read bundle" : detail, streamError);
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
        ArrayList<Part> parts = parts();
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
