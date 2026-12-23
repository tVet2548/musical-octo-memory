// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import java.io.IOException;
import java.util.List;
import java.util.stream.Collectors;

public final class BundleSelectionTest {
    private static final String ARCHIVE = "idroid_a17_prewarmed.tar.zst";
    private static final String PART = ARCHIVE + ".part";

    public static void main(String[] args) throws IOException {
        BundleSelection<String> files = new BundleSelection<>();
        files.add("uri2", PART + "002", false);
        files.add("uri0", PART + "000", false);
        files.add("uri1", PART + "001", false);
        files.add("manifest", "SHA256SUMS.txt", false);
        check(sources(files).equals(List.of("uri0", "uri1", "uri2")), "sort picker results by chunk number");
        check("manifest".equals(files.checksums), "keep selected manifest");

        BundleSelection<String> folder = new BundleSelection<>();
        folder.add("ignored", "idroid.apk", true);
        folder.add("ignored", "notes.txt", true);
        folder.add("folder1", PART + "001", true);
        folder.add("folder0", PART + "000", true);
        check(sources(folder).equals(List.of("folder0", "folder1")), "discover chunks using only the folder grant");

        BundleSelection<String> single = new BundleSelection<>();
        single.add("whole", ARCHIVE, false);
        check(sources(single).equals(List.of("whole")), "accept a standalone archive");
        single.add("chunk", PART + "000", false);
        fails(single::ordered, "both the full archive and split chunks");

        BundleSelection<String> gap = new BundleSelection<>();
        gap.add("uri2", PART + "002", false);
        fails(gap::ordered, "Missing chunk part000");
        gap.add("uri0", PART + "000", false);
        fails(gap::ordered, "Missing chunk part001");
        fails(() -> gap.add("different-uri0", PART + "000", false), "Duplicate chunk");
        fails(() -> gap.add("invalid", "idroid.apk", false), "Unexpected file");
        System.out.println("Bundle selection regression tests passed");
    }

    private static List<String> sources(BundleSelection<String> selection) throws IOException {
        return selection.ordered().stream().map(file -> file.source).collect(Collectors.toList());
    }

    private static void check(boolean valid, String message) {
        if (!valid) throw new AssertionError(message);
    }

    private interface CheckedAction { void run() throws IOException; }

    private static void fails(CheckedAction action, String message) throws IOException {
        try {
            action.run();
        } catch (IOException e) {
            if (!e.getMessage().contains(message)) throw e;
            return;
        }
        throw new AssertionError("Expected rejection: " + message);
    }
}
