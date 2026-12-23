<!-- coderabbit-ai-generated:v1 -->

# Upload a validated build to Gofile

The `iDroid A17` workflow has an `upload` option, disabled by default for manual runs. Enable it to upload the validated APK, every split archive part and `SHA256SUMS.txt` to one new Gofile folder after the APK build, iOS boot, archive checks and import replay pass. Set the GitHub Actions secret `GOFILE_API_TOKEN` to your Gofile account token. The link is written to the Actions job summary after each successful upload. **Gofile creates a public share link**, and a public repository's Actions summary is publicly visible.

The APK is temporarily stored as the `android-full` GitHub Actions artifact to transfer it between runners. It can appear before the ARM job completes. Firmware parts are read directly on the ARM runner and are not uploaded as public GitHub artifacts. Existing private `prewarm` and `publish` options retain their behavior.

Uploads are sequential. Each file is submitted once, with no automatic retries; if a response is lost or Gofile returns 429, inspect the account and the job summary before trying again to avoid duplicates. Checksums, part sequence and APK ZIP integrity are verified before making the first request. A failed later upload leaves a partial folder with its link in the summary.

The repository's workflow must first be on the default branch for GitHub's **Run workflow** button to appear. Choose **Actions → iDroid A17 → Run workflow**, then enable `upload` to use Gofile. Test runs with `upload` disabled do not contact Gofile. The modified APK is debug signed and may not update another installation signed with a different key.
