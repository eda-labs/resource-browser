# EDA Resource Browser

## Generating

Requires `kubectl`, `uv` and [mikefarah/yq](https://github.com/mikefarah/yq) v4+
(not the Python `yq` package, which is a jq wrapper and has incompatible syntax).

```bash
bash static/get-crds.sh
```

Check the generated files in the dev server:

```bash
pnpm run dev
```
