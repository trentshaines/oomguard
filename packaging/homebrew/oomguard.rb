# Copy of Formula/oomguard.rb in github.com/trentshaines/homebrew-tap. Per release: update the
# url, then sha256 from `curl -sL <url> | shasum -a 256`.
class Oomguard < Formula
  desc "Early OOM killer for macOS: kills the biggest job before memory runs out"
  homepage "https://github.com/trentshaines/oomguard"
  url "https://github.com/trentshaines/oomguard/archive/refs/tags/v0.4.0.tar.gz"
  sha256 "c767e457a6cb62a98dfb4cbb2573f2732a9279fa18b5a09e20161b78a302de86"
  license "MIT"

  # Builds with the Swift 6 in Xcode or the Command Line Tools.
  depends_on macos: :ventura

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release"
    bin.install ".build/release/oomguard"
    pkgshare.install "config.example.toml"
  end

  service do
    run [opt_bin/"oomguard", "run"]
    keep_alive true
    process_type :interactive
    log_path var/"log/oomguard.log"
    error_log_path var/"log/oomguard.log"
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/oomguard version")
    assert_match "pressure:", shell_output("#{bin}/oomguard status")
  end
end
