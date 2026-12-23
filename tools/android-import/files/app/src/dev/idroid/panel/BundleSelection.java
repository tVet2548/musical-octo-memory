// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import java.io.IOException;
import java.util.ArrayList;
import java.util.Locale;
import java.util.Map;
import java.util.TreeSet;
import java.util.TreeMap;
import java.util.regex.Pattern;

/** Resolve one archive or a complete, ordered set of named chunks. */
final class BundleSelection<T> {
    static final String ARCHIVE = "idroid_a17_prewarmed.tar.zst";
    static final String CHECKSUMS = "SHA256SUMS.txt";
    private static final String PART = ARCHIVE + ".part";
    private static final Pattern CHUNK = Pattern.compile(Pattern.quote(PART) + "[0-9]{3}");

    static boolean isChunk(String name) {
        return name != null && CHUNK.matcher(name).matches();
    }

    static final class File<T> {
        final T source;
        final String name;
        String hash;

        File(T source, String name) {
            this.source = source;
            this.name = name;
        }
    }

    private final TreeMap<Integer, File<T>> chunks = new TreeMap<>();
    private File<T> archive;
    T checksums;

    void add(T source, String name, boolean fromFolder) throws IOException {
        if (isChunk(name)) {
            int index = Integer.parseInt(name.substring(PART.length()));
            if (chunks.put(index, new File<>(source, name)) != null)
                throw new IOException("Duplicate chunk " + name);
        } else if (ARCHIVE.equals(name)) {
            if (archive != null) throw new IOException("More than one " + ARCHIVE);
            archive = new File<>(source, name);
        } else if (CHECKSUMS.equals(name)) {
            if (checksums != null) throw new IOException("Duplicate " + CHECKSUMS);
            checksums = source;
        } else if (!fromFolder) {
            throw new IOException(name == null ? "Android did not provide a name for a selected file"
                    : "Unexpected file: " + name + ". Choose " + ARCHIVE + " or all of its .part files.");
        }
    }

    static <T> void applyChecksums(ArrayList<File<T>> files, Map<String, String> hashes) throws IOException {
        TreeSet<String> missing = new TreeSet<>(hashes.keySet());
        for (String name : missing) {
            if (!isChunk(name)) throw new IOException("SHA256SUMS.txt does not describe this split bundle");
        }
        for (File<T> file : files) missing.remove(file.name);
        if (!missing.isEmpty())
            throw new IOException("Missing from your selection: " + String.join(", ", missing));
        for (File<T> file : files) {
            file.hash = hashes.get(file.name);
            if (file.hash == null)
                throw new IOException(file.name + " is not listed in SHA256SUMS.txt. Use files from the same download.");
        }
    }

    ArrayList<File<T>> ordered() throws IOException {
        ArrayList<File<T>> files = new ArrayList<>();
        if (archive != null) {
            if (!chunks.isEmpty())
                throw new IOException("Found both the full archive and split chunks. Use Choose files to select one format.");
            files.add(archive);
            return files;
        }
        if (chunks.isEmpty()) throw new IOException("No pre-warmed archive or chunks found");
        for (int i = 0; i <= chunks.lastKey(); i++) {
            File<T> file = chunks.get(i);
            if (file == null)
                throw new IOException(String.format(Locale.ROOT, "Missing chunk part%03d. Select all parts together.", i));
            files.add(file);
        }
        return files;
    }
}
