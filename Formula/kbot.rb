class Kbot < Formula
  desc "Toolkit for working with Total Annihilation game assets"
  homepage "https://github.com/coreprime/kbot"
  license "MIT"

  # Head-only: every install builds the latest main from source, so
  # `brew reinstall kbot` picks up new upstream commits.
  head "https://github.com/coreprime/kbot.git", branch: "main"

  depends_on "go" => :build
  depends_on "node" => :build

  def install
    ENV["CGO_ENABLED"] = "0"

    # The Studio web app is built with Vite and embedded into the binary by
    # internal/studio (go:embed all:web/dist).
    system "npm", "install", "--no-fund", "--no-audit"
    cd "internal/studio/web" do
      system "npx", "vite", "build"
    end

    system "go", "build",
           *std_go_args(ldflags: "-s -w -X github.com/coreprime/kbot/cmd/kbot/internal/cli.Version=head"),
           "./cmd/kbot"
    bin.install "kbot"
  end

  def caveats
    <<~EOS
      This formula builds from source on every install/reinstall (Go + Node).
      To pick up new commits from main, run:

          brew reinstall kbot

      For `brew upgrade` to track releases automatically, move this formula
      into a tap repository (e.g. coreprime/homebrew-tap) and start tagging
      versioned releases.
    EOS
  end

  test do
    assert_match "kbot", shell_output("#{bin}/kbot --help")
  end
end
