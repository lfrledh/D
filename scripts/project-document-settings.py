"""Emit Xcode's two document settings from the stable Swift package format."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Packages/UI/Sources/DWorkbench/Project/ProjectModels.swift"
IDENTITY = ROOT / "Release/Identity.xcconfig"


def projection(source):
    # A source format change must fail closed instead of silently using the last values.
    blocks = re.findall(r"^public enum ProjectPackageFormat \{\n(.*?)^\}", source, re.M | re.S)
    if len(blocks) != 1:
        raise ValueError("需要唯一的 ProjectPackageFormat")
    result = {}
    for key, field, valid in (
        ("D_DPROJECT_EXTENSION", "filenameExtension", r"[a-z0-9]+"),
        ("D_DPROJECT_TYPE", "typeIdentifier", r"[a-z0-9-]+(?:\.[a-z0-9-]+)+"),
    ):
        lines = re.findall(rf"^[ \t]*public static let {field} = (.*)$", blocks[0], re.M)
        if len(lines) != 1 or not re.fullmatch(rf'"{valid}"', lines[0]):
            raise ValueError(f"项目文件常量不唯一或格式不符：{field}")
        result[key] = lines[0][1:-1]
    return result


def checked(source=SOURCE, config=IDENTITY):
    values = projection(source.read_text())
    lines = [line.strip() for line in config.read_text().splitlines()
             if line.strip().startswith(tuple(values))]
    if sorted(lines) != sorted(f"{key} = {value}" for key, value in values.items()):
        raise ValueError("项目文件标识与 Swift 不符，请核对 project-document-settings.py 输出")
    return values


if __name__ == "__main__":
    for key, value in projection(SOURCE.read_text()).items():
        print(f"{key} = {value}")
