"""D 1.0 R3 图像节点实验，基于 59b6fbc。请在可信 D 仓库根目录运行
python3 -B - < /path/to/D-R3-image-check-59b6fbc.py

仅在独立临时目录试验生成器，不修改仓库，不下载模型。
允许输入只说明生成器的行为，不能推断权重可运行或发布审批已通过。
若输出与本轮审计观察不同，以非零状态退出，需人工核对变化原因。
"""
import hashlib
import json
from pathlib import Path
from scripts.tests.test_text_nodes import CATALOG, LANG, TOOLS, TextNodes, generate, write

OBSERVED = {
    "normal": "可登记",
    "unavailable": "撤供标志生效",
    "q8extension": "同类新增被拒",
    "q8offer": "撤供标志未传递",
    "replace": "同编号可换版本",
    "label": "允许错标规模和精度",
    "date": "允许不存在的日期",
    "origin": "允许引用旧版来源",
    "small": "允许声明一字节的权重文件",
}


def change_revision(value, old, new):
    return json.loads(json.dumps(value).replace(old, new))


def observe(case, root):
    baseline = generate(root)
    catalog = json.loads(baseline[CATALOG])
    kind = "q8" if case.startswith("q8") else "bf16"
    key = "flux2-klein-4b-" + kind
    source = next(e for e in catalog["entries"] if e["id"] == key)
    wrapper = json.loads((root / source["provenance"]).read_bytes())

    if case == "q8offer":
        write(root / source["provenance"], dict(wrapper, offered=False))
        if generate(root) != baseline:
            return "撤供标志改变了输出，需复核"
        return OBSERVED[case]

    rev_a = "a" * 40
    entry = change_revision(source, source["revision"], rev_a)
    manifest = change_revision(wrapper, source["revision"], rev_a)
    manifest["scaleCheckedAt"] = "2026-12-19"
    entry["id"] = "qa-image"
    path = Path(source["provenance"]).with_name("flux2-qa-image-model.json")
    entry["provenance"] = str(path)
    catalog["entries"].append(entry)
    for locale in ("en", "zh-Hans"):
        file = root / LANG / (locale + ".json")
        data = json.loads(file.read_bytes())
        for field in ("memory", "spec"):
            template = "modelManagement.catalog.{}." + field
            data["strings"][template.format(entry["id"])] = data["strings"][template.format(key)]
        write(file, data)

    if case == "label":
        entry["title"] = "FLUX.2 Klein 99B · Q2"
    elif case == "origin":
        entry["acquisitionDisclosure"] = source["acquisitionDisclosure"]
        assert source["revision"] in json.dumps(entry["acquisitionDisclosure"])
    elif case == "unavailable":
        manifest["offered"] = False
    elif case == "date":
        manifest["scaleCheckedAt"] = "2026-99-95"
    elif case == "small":
        index = next(i for i, item in enumerate(entry["files"]) if item["path"].endswith(".safetensors"))
        assert manifest["files"][index]["path"] == entry["files"][index]["path"]
        entry["files"][index]["size"] = 1
        manifest["files"][index]["size"] = 1
    write(root / path, manifest)
    write(root / CATALOG, catalog)
    try:
        out = generate(root)
    except ValueError as error:
        if case == "q8extension" and "unexpected Klein BF16 adapter contract" in str(error):
            return OBSERVED[case]
        return "拒绝，需核对原因 " + str(error)[:125]
    if case == "q8extension":
        return "生成器已允许，仍需核对注册和运行"
    assert len(json.loads(out[CATALOG])["entries"]) == 21 and out == generate(root)
    assert all(rev_a in out[file] for file in (CATALOG, TOOLS["INDEX"], TOOLS["BACKEND"]))
    row = next(line for line in out[TOOLS["INDEX"]].splitlines() if "qa-image" in line)
    assert ("offered: false" if case == "unavailable" else "offered: true") in row
    if case == "label":
        assert "99B" in row and "Q2" in row
    if case == "date":
        assert "2026-99-95" in row
    if case == "replace":
        # 在临时目录固定第一版，再测试第二版。只检查生成阶段，发布摘要仍应单独审核。
        for file, data in out.items():
            (root / file).parent.mkdir(exist_ok=True, parents=True)
            (root / file).write_text(data)
        stamp = root / CATALOG.with_suffix(".sha256")
        stamp.write_text(hashlib.sha256(out[CATALOG].encode()).hexdigest() + "\n")
        rev_b = "b" * 40
        write(root / CATALOG, change_revision(catalog, rev_a, rev_b))
        write(root / path, change_revision(manifest, rev_a, rev_b))
        new = generate(root)
        assert new == generate(root) and len(json.loads(new[CATALOG])["entries"]) == 21
        assert all(rev_a not in data for data in new.values())
        assert all(rev_b in new[file] for file in (CATALOG, TOOLS["INDEX"], TOOLS["BACKEND"]))
        assert stamp.read_text().strip() != hashlib.sha256(new[CATALOG].encode()).hexdigest()
    return OBSERVED[case]


def main():
    changed = 0
    if not __debug__:
        raise RuntimeError("请用未关闭断言的 Python 运行。")
    for case, expected in OBSERVED.items():
        test = TextNodes()
        try:
            test.setUp()
            result = observe(case, test.root)
        except Exception as error:
            result = "需检查 " + type(error).__name__ + " " + str(error)[:125]
        finally:
            test.doCleanups()
        changed += (result != expected)
        print(case.ljust(14), result)
    print("与 59b6fbc 审计观察不同的项目数", changed)
    raise SystemExit(1 if changed else 0)


if __name__ == "__main__":
    main()
