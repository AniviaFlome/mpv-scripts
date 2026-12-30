{ pkgs ? import <nixpkgs> { }, withPaddleOCR ? false }:

pkgs.mkShell {
  packages = with pkgs; [
    lua-language-server
    stylua
    luajit
    ffmpeg
    socat
    tesseract
    ccache
    (python3.withPackages (ps: with ps; [
      rapidocr-onnxruntime
      easyocr
      imagesize
      pypdfium2
    ] ++ pkgs.lib.optionals withPaddleOCR [
      paddleocr
    ]))
  ];
}
