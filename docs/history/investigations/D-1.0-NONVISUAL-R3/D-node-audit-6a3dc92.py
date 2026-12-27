"""D 1.0 R2 模型接入独立复核，用于 6a3dc92 或相同生成器。

在 D 仓库根用 Python 3.12 执行 python3 -B <本脚本>，TMPDIR 使用可弃测试目录。
复用仓库的 TextNodes 测试夹具，以正式目录为只读对照，所有新增和变更均为合成样本，无下载或正式目录写入。
脚本为观测工具。退出 0 仅表示复跑完成。ACCEPTED 表示该配置通过生成过程，未编译 Swift 或加载权重。
first、append 是正常接入对照。duplicate 应被拒绝。其余观察需要结合报告核对。
image 检查图像清单验证和生成物范围，须另行验证后端是否可加载。
仅从可信 D 源码快照根目录运行，勿使用 -O。
模拟下版兼容表的实验仅修改夹具中的副本和本进程的基准值，与当前发行清单无关。
"""
import hashlib
import json
import runpy
import shutil

if not __debug__:
    raise RuntimeError("请启用 Python 断言")


suite = runpy.run_path("scripts/tests/test_text_nodes.py")
tools = suite["TOOLS"]
catalog = suite["CATALOG"]
generate = suite["generate"]
write = suite["write"]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def revised(value, old, new):
    return json.loads(json.dumps(value).replace(old, new))


def model_name(case):
    if case == "processor":
        return "qwen35-9b-q4"
    if case == "validation":
        return "qwen25-1.5b-q4"
    return "qwen25-0.5b-q4"


def probe(fixture, case):
    root = fixture.root
    base = generate(root)
    if case == "image":
        # 新增同类型的第四款图像条目，不在开发仓库落盘。
        folder = tools["BACKEND"].parent / "Resources"
        (root / folder).mkdir(parents=True, exist_ok=True)
        for path in sorted((tools["ROOT"] / folder).glob("flux2-*-model.json")):
            shutil.copyfile(path, root / folder / path.name)
        doc = json.loads(base[catalog])
        tools["check_image_contracts"](root, doc)
        sample = json.loads((root / folder / "flux2-klein-bf16-model.json").read_bytes())
        entry = next(x for x in doc["entries"] if x["revision"] == sample["revision"])
        new_revision = "a" * 40
        extra = revised(entry, sample["revision"], new_revision)
        extra["id"] = "audit-image-bf16"
        sample["revision"] = new_revision
        # 保持目录和后端清单同步，即使权重摘要随修订改变。
        original = next(x for x in sample["files"] if x["path"].endswith(".safetensors"))
        prior = original.get("digest", original.get("sha256"))
        assert len(prior) == 64 and prior in json.dumps(extra)
        sample = revised(sample, prior, "5" * 64)
        extra = revised(extra, prior, "5" * 64)
        write(root / folder / "flux2-audit-bf16-model.json", sample)
        doc["entries"].append(extra)
        write(root / catalog, doc)
        result = generate(root)
        produced = json.loads(result[catalog])
        tools["check_image_contracts"](root, produced)
        assert len(produced["entries"]) == 21
        assert sum((x.get("workflowIdentity") or "").startswith("image:") for x in produced["entries"]) == 4
        present = [str(k) for k,v in result.items() if new_revision in v]
        print("image", "ACCEPTED", "图像 3 → 4，新修订进入的生成文件", present)
        return

    spec = fixture.nodes / model_name(case) / "node.json"
    node = json.loads(spec.read_bytes())
    bundle = root / suite["RES"]
    manifest = json.loads((bundle / node["manifest"]).read_bytes())
    index = tools["INDEX"]

    def save():
        dest = bundle / node["manifest"]
        write(dest, manifest)
        node["manifestSHA256"] = digest(dest.read_bytes())
        write(spec, node)

    def replace_file(name, data):
        item = next(x for x in manifest["files"] if x["name"] == name)
        item.update(algorithm="sha256", size=len(data), checksum=digest(data))
        (spec.parent / name).write_bytes(data)

    def replace_weight(checksum):
        item = next(x for x in manifest["files"] if x["name"].endswith(".safetensors"))
        item["checksum"] = checksum

    if case == "validation":
        assert node["previouslyVerified"] is False
        node["previouslyVerified"] = True
        write(spec, node)
        result = generate(root)
        print(case, "ACCEPTED", "新增实测标记数",
              result[index].count("previouslyRealModelVerified") - base[index].count("previouslyRealModelVerified"))
        return

    ident = "audit-extension"
    first_revision = "6" * 40
    src_revision = manifest["revision"]
    repo = manifest["repository"]
    node = revised(node, src_revision, first_revision)
    manifest = revised(manifest, src_revision, first_revision)
    spec = fixture.nodes / ident / "node.json"
    spec.parent.mkdir()
    node.update(id=ident, profileIndex=52, catalogIndex=20, manifest="audit.json", previouslyVerified=False)
    manifest.update(directoryName="Audit")
    old_weight = next(x["checksum"] for x in manifest["files"] if x["name"].endswith(".safetensors"))
    replace_weight("6" * 64)
    for language in ("en.json", "zh-Hans.json"):
        path = root / suite["LANG"] / language
        data = json.loads(path.read_bytes())
        for field in ("spec", "memory"):
            data["strings"][f"modelManagement.catalog.{ident}.{field}"] = "QA"
        write(path, data)
    save()
    first = generate(root)
    entries = json.loads(first[catalog])["entries"]
    assert first == generate(root) and len(entries) == 21
    assert entries[:-1] == json.loads(base[catalog])["entries"]
    assert f'id: "{repo}@{first_revision}"' in first[index]
    (root / catalog).write_bytes(first[catalog].encode())
    (root / catalog.with_suffix(".sha256")).write_text(digest(first[catalog].encode()) + "\n")

    if case == "first":
        print(case, "ACCEPTED", "同仓两种修订 20 → 21，原条目相同，重复生成一致")
        return
    if case == "append":
        node = revised(node, first_revision, "7" * 40)
        manifest = revised(manifest, first_revision, "7" * 40)
        manifest.update(directoryName="AuditNext")
        node.update(id="audit-next", profileIndex=53, catalogIndex=21, manifest="audit-next.json")
        spec = fixture.nodes / node["id"] / "node.json"
        spec.parent.mkdir()
        replace_weight("7" * 64)
        for language in ("en.json", "zh-Hans.json"):
            path = root / suite["LANG"] / language
            data = json.loads(path.read_bytes())
            for field in ("spec", "memory"):
                data["strings"][f"modelManagement.catalog.audit-next.{field}"] = "QA"
            write(path, data)
        save()
        second = generate(root)
        assert json.loads(second[catalog])["entries"][:-1] == entries
        assert second == generate(root)
        print(case, "ACCEPTED", "使用不同目录 ID 追加 20 → 21 → 22，前 21 项保持不变")
        return
    if case == "freeze":
        # 假设后续版本按原规则将刚发布的节点纳入历史清单，仅操作临时夹具。
        baseline = fixture.nodes / "compatibility-725fcff.json"
        frozen = json.loads(baseline.read_bytes())
        frozen["identities"][ident] = tools["recipe_digest"](entries[-1])
        write(baseline, frozen)
        old = generate.__globals__["FROZEN_DIGEST"]
        try:
            generate.__globals__["FROZEN_DIGEST"] = digest(baseline.read_bytes())
            result = generate(root)
            print(case, "ACCEPTED", "相同档案 ID 个数，应为 1",
                  result[index].count(f'profile: .init(id: "{repo}",'))
        finally:
            generate.__globals__["FROZEN_DIGEST"] = old
        return
    if case == "replace":
        node = revised(node, first_revision, "7" * 40)
        manifest = revised(manifest, first_revision, "7" * 40)
        replace_weight("7" * 64)
    elif case == "processor":
        replace_file("preprocessor_config.json", b"{}")
    elif case in ("context", "scale"):
        config = dict(model_type="qwen2", hidden_size=896, num_hidden_layers=24, num_attention_heads=14,
                      num_key_value_heads=2, vocab_size=151936, intermediate_size=4864,
                      quantization=dict(bits=4, group_size=64),
                      max_position_embeddings=1 if case == "context" else 32768)
        replace_file("config.json", json.dumps(config).encode())
        if case == "scale":
            node.update(sizeTag="72B", title="Qwen 72B · 4-bit", displayTitle="Qwen 72B · 4-bit")
            node["scale"]["billions"] = "72"
    elif case == "duplicate":
        replace_weight(old_weight)
    else:
        raise RuntimeError("未知场景")
    save()
    result = generate(root)
    tools["check_image_contracts"](tools["ROOT"], json.loads(result[catalog]))
    if case == "replace":
        print(case, "ACCEPTED", "原 20 项未变", json.loads(result[catalog])["entries"][:-1] == entries[:-1],
              "先前第 21 项的修订仍存在", "text:" + first_revision in result[catalog])
    else:
        print(case, "ACCEPTED")


for name in ("first", "append", "duplicate", "replace", "freeze", "processor", "context", "scale", "validation", "image"):
    fixture = suite["TextNodes"]()
    fixture.setUp()
    try:
        probe(fixture, name)
    except ValueError as failure:
        print(name, "REJECTED", failure)
    finally:
        fixture.doCleanups()
