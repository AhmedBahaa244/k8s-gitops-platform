# المرحلة 2: Helm

في المرحلة الأولى كان كل resource في ملف YAML لوحده. ده كويس للتعلم، لكن فيه مشكلة عملية: عشان تعمل نسخة تانية من نفس المشروع (staging مثلاً) بتنسخ كل الملفات وتغيّر فيها باليد، وبعد شهر الملفات بتبقى مختلفة ومحدش عارف ليه.

Helm بيحل ده بحاجتين بس: **template** و **values**.

## الفكرة في سطرين

- الـ **template** هو نفس الـ YAML اللي انت كتبته، بس فيه أماكن فاضية بتتملى من الـ values: `{{ .Values.api.replicas }}`.
- الـ **values** ملف فيه القيم: عدد النسخ، الصور، الموارد، إلخ.

`helm template` بيجمع الاتنين ويطلع YAML عادي. تقدر تشوفه قبل ما تطبقه:

```bash
helm template orderflow chart/orderflow -f chart/orderflow/values-kind.yaml | less
```

`helm upgrade --install` بيعمل نفس الحاجة ويطبق الناتج، وبيحفظ نسخة من كل release عشان تقدر ترجع لورا.

## إيه اللي اتغير في المشروع

الملفات نفسها، الموارد نفسها، والـ proof نفسه. اللي اتغير إن القيم اللي كانت مكتوبة جوّه الـ YAML بقت في `values.yaml`:

| كان في المرحلة 1 | بقى في المرحلة 2 |
|---|---|
| `replicas: 2` في `api.yaml` | `api.replicas` في `values.yaml` |
| الصور والأرقام في كل ملف | `images.*` و `resources` في `values.yaml` |
| نسخة تانية من الملفات لبيئة تانية | ملف values تاني: `values-kind.yaml` |

والـ namespace فضل بره الـ chart في `platform/namespace.yaml`، لأن الـ namespace هو اللي شايل labels الـ Pod Security، ومش منطقي إن chart التطبيق يتحكم فيها.

والـ Secret فضل برضه بره الـ chart، بيتعمل بـ `scripts/create-secret.sh`. مفيش `templates/secret.yaml` وده مقصود.

## الأوامر

```bash
helm lint chart/orderflow --strict                                  # فحص الـ chart نفسه
helm template orderflow chart/orderflow -f chart/orderflow/values-kind.yaml   # شوف الـ YAML قبل التطبيق
helm upgrade --install orderflow chart/orderflow -n orderflow -f chart/orderflow/values-kind.yaml
helm list -n orderflow
helm history orderflow -n orderflow
helm rollback orderflow 1 -n orderflow
```

## إيه اللي بيحصل تحت

**الـ release.** Helm بيحفظ كل إصدار في Secret جوّه الـ namespace (اسمه `sh.helm.release.v1.orderflow.v1`). ده اللي بيخلي `helm rollback` ممكن: عنده الـ manifest القديم.

**الترتيب.** Helm بيعرف إن الـ Namespace و ConfigMap و Service بييجوا قبل الـ Deployment، وإن الـ CRDs قبل أي حاجة بتستخدمها. مش لازم ترتب الملفات بنفسك.

**`--wait`.** بيخلي Helm يستنى لحد ما كل resource يبقى جاهز. من غيره الأمر بيرجع قبل ما البودات تشتغل.

**`--atomic`.** لو التطبيق فشل، بيرجع للإصدار السابق تلقائيًا. مش مستخدم في الـ proof عشان عايزين نشوف الفشل، لكنه في الشغل الحقيقي.

**الـ ownership.** أي resource اتعمل بـ Helm بقى عنده label `app.kubernetes.io/managed-by: Helm`. لو حد عدّل فيه باليد، `helm diff` (plugin) أو `helm upgrade` هيبان الفرق.

## الفرق بين Helm و kubectl

`kubectl apply` بيطبق الملفات وخلاص: مش عارف إيه اللي كان موجود قبل كده ولا إيه اللي اتشال. Helm شايل قائمة الموارد في كل release، فـ `helm upgrade` بيمسح اللي اتشال من الـ chart، و`helm uninstall` بيمسح كل حاجة الـ release عملها.

## أسئلة الانترفيو

**إيه الفرق بين Helm و Kustomize؟**
Helm بيستخدم templating و values، وعنده مفهوم الـ release (تاريخ وإصدارات وrollback). Kustomize بيعدّل YAML موجود بـ overlays من غير templates، ومدمج في kubectl. Helm أنسب لما تحتاج نشر متكرر بإعدادات مختلفة، Kustomize أنسب لتعديل manifests جاهزة.

**فين بتخزن الـ values في الشغل الحقيقي؟**
في git، ملف لكل بيئة (`values-staging.yaml`, `values-prod.yaml`). الأسرار لا: دي بتتجاب من External Secrets أو Sealed Secrets.

**ليه مفيش Secret في الـ chart؟**
لأن أي حد عنده الريبو هيبقى عنده الباسورد، وأي fork هينسخه. الـ chart بيشير للـ Secret بالاسم، وإنشاءه مسؤولية سكربت منفصل.

**إيه اللي يخلي `helm rollback` يشتغل؟**
Helm بيحفظ manifest كل release في Secret جوّه الـ namespace، فبيرجع يطبق النسخة القديمة.

**لو الـ chart اتطبق مرتين في نفس الـ namespace؟**
الأسماء ثابتة في الـ chart ده، فالـ release التاني هيتعارض مع الأول. ده اختيار مقصود: release واحد لكل namespace. لو عايزين كذا release، الأسماء تتبني على `{{ .Release.Name }}`.
