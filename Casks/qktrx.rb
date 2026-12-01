cask "qktrx" do
  version "0.1.4"
  sha256 "5153ac59008783b6ba4216116ac007934bf7d08e08d7f0a1df40f59d60c67f10"

  url "https://github.com/kelev-games/qktrx-releases/releases/download/v#{version}/qktrx-#{version}-darwin-arm64.dmg"
  name "qktrx"
  desc "Course editor for 13 Duck Race"
  homepage "https://github.com/kelev-games/qktrx-releases"

  auto_updates true
  depends_on arch: :arm64, macos: :ventura

  app "qktrx.app"
end
