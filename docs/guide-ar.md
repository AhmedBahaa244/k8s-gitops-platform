# دليل المشروع خطوة بخطوة

المشروع اسمه orderflow: تطبيق صغير بيتعامل مع tasks، متقسم على Kubernetes بملفات YAML عادية من غير Helm ولا ArgoCD. الهدف من الدليل إنك تفهم كل resource ليه موجود، وإيه اللي بيحصل تحته، وإزاي تتأكد إنه شغال.

## الصورة الكبيرة

في أربع حاجات بتشتغل جوه الكلاستر:

- `frontend`: nginx بيقدّم صفحة HTML بسيطة فيها قائمة الـ tasks.
- `api`: خدمة Node/Express بتقرأ وتكتب الـ tasks في Postgres، وبتخزن قائمة الـ tasks في Redis لمدة 30 ثانية.
- `postgres`: قاعدة البيانات، عندها volume بتاعها.
- `redis`: كاش، مش مصدر حقيقة. لو وقع، التطبيق يفضل شغال.

الطلب بيجي من بره كده: المتصفح → ingress-nginx → (مسار `/api` → خدمة `api`) أو (مسار `/` → خدمة `frontend`) → البود المناسب.

> **تحديث (المرحلة 2):** الملفات اللي كانت في `k8s/` بقت جوه Helm chart في `chart/orderflow/templates/`، وبنفس الأسماء والترتيب. الشرح تحت لسه صح، بس المسارات اتغيّرت، والفرق بين الـ YAML العادي والـ chart مشروح في `docs/phase-2-helm-ar.md`.

الملفات (دلوقتي جوه الـ chart) بالترتيب اللي المفروض تتطبق بيه:

| الملف | فيه إيه |
|---|---|
| `platform/namespace.yaml` | الـ namespace والـ Pod Security labels |
| `templates/configmap.yaml` | ConfigMap و Secret |
| `templates/postgres.yaml` | Service (headless) + StatefulSet + volumeClaimTemplate |
| `templates/redis.yaml` | Service + Deployment |
| `templates/api.yaml` | Service + Deployment بتاع الـ API |
| `templates/frontend.yaml` | Service + Deployment بتاع الواجهة |
| `templates/ingress.yaml` | Ingress |
| `templates/security.yaml` | ServiceAccounts و Role و RoleBinding و NetworkPolicies |
| `templates/hpa.yaml` | HorizontalPodAutoscaler |
| `templates/pdb.yaml` + `templates/janitor.yaml` | PodDisruptionBudgets و janitor CronJob |
| `templates/backup.yaml` | PVC و CronJob للباك أب و Job للاسترجاع |

---

## المرحلة 1: الـ namespace و Pod Security

**ليه موجود؟** الـ namespace بيعزل المشروع عن باقي الكلاستر، والأسماء جواه مش بتتعارض مع غيره.

**إيه اللي بيحصل تحت؟** الـ labels اللي على الـ namespace (`pod-security.kubernetes.io/enforce: restricted`) بتخلي الـ API server نفسه يرفض أي بود مش مطابق: يشتغل root، أو معاه capabilities زيادة، أو من غير seccomp profile. يعني الأمان مفروض من الكلاستر مش من نية المطوّر.

**اتأكد بنفسك:**
```bash
kubectl get ns orderflow --show-labels
kubectl -n orderflow run bad --image=nginx --restart=Never      # هتترفض
```

---

## المرحلة 2: ConfigMap و Secret

**ليه موجودين؟** الإعدادات مش المفروض تبقى جوه الـ image. الـ ConfigMap للإعدادات العادية (اسم الداتابيز، مدة الكاش)، والـ Secret لكلمة السر والـ connection strings.

**إيه اللي بيحصل تحت؟** البود بيستقبلهم كـ environment variables. الفرق بينهم إن الـ Secret بيترمّز base64 (تشفير شكلي، مش أمان حقيقي) وبيتعامل معاه الكلاستر بحذر أكبر: مش بيظهر في `kubectl describe`، وبيتقدر تشفّره في etcd.

**الـ Secret مش موجود في git خالص.** الملف `01-config.yaml` فيه الـ ConfigMap بس. كلمة السر بيتعملها توليد عشوائي وقت النشر عن طريق `scripts/create-secret.sh`، والسكربت بيعملها `kubectl apply` مباشرة، فالكلاستر هو اللي شايل النسخة الوحيدة. الـ CI بيفشل لو أي حد حط `kind: Secret` جوه `k8s/`.

جرّب بنفسك:

```bash
./scripts/create-secret.sh            # كلمة سر عشوائية جديدة
kubectl -n orderflow get secret db-credentials
```

**ليه ده مش كفاية لوحده؟** الـ Secret في Kubernetes بيتخزن base64 جوه etcd، وده ترميز مش تشفير. في شغل حقيقي بتستخدم Sealed Secrets أو External Secrets مع Vault، ومعاها سياسة تدوير (rotation).

**اتأكد:**
```bash
kubectl -n orderflow get configmap app-config -o yaml
kubectl -n orderflow get secret db-credentials
```

---

## المرحلة 3: Postgres — StatefulSet و PVC

**ليه StatefulSet مش Deployment؟** لأن البود محتاج هوية ثابتة (`postgres-0`) و volume بيفضل مربوط بيه حتى لو البود اتمسح أو اتنقل. الـ Deployment بيعطي بودات متبدلة بأسماء عشوائية، وده مش ينفع مع داتابيز.

**إيه اللي بيحصل تحت؟** `volumeClaimTemplates` بتخلي الكلاستر يعمل PVC لكل replica تلقائيًا (`data-postgres-0`). لما البود يقع، الـ StatefulSet بيعيد إنشاء بود بنفس الاسم وبيركّب نفس الـ PVC، فالبيانات بتفضل موجودة. الـ Service بتاعته `clusterIP: None` (headless) عشان الـ DNS يرجع عنوان البود نفسه مش عنوان service افتراضي.

**الـ probes:** `pg_isready` في startup (عشان الداتابيز بتاخد وقت في أول تشغيل) و readiness (يخرج من الـ endpoints لو مش جاهز) و liveness (يعيد التشغيل لو اتعلّق).

**اتأكد إن البيانات بتعيش:**
```bash
kubectl -n orderflow exec statefulset/postgres -- psql -U orderflow -d orderflow -c 'select count(*) from tasks'
kubectl -n orderflow delete pod postgres-0
kubectl -n orderflow get pods -w          # هيرجع Ready
kubectl -n orderflow exec statefulset/postgres -- psql -U orderflow -d orderflow -c 'select count(*) from tasks'
```
نفس العدد. ده بالظبط اللي الـ CI بيتأكد منه.

---

## المرحلة 4: Redis

**ليه؟** قائمة الـ tasks بتتقرأ كتير، فبنخزنها في Redis 30 ثانية. أي كتابة بتمسح الكاش.

**ليه Deployment مش StatefulSet؟** لأن مفيش بيانات لازم تعيش. لو البود وقع، الكاش بيروح والتطبيق بيرجع للداتابيز. ده اختيار مقصود: الكاش مش مصدر حقيقة.

**اتأكد إن الكاش شغال:**
```bash
curl -s -H 'Host: orderflow.local' http://localhost/api/tasks | jq .source   # database
curl -s -H 'Host: orderflow.local' http://localhost/api/tasks | jq .source   # cache
```

---

## المرحلة 5: الـ API — Deployment و probes و resources

**ليه 2 replicas؟** عشان لو بود وقع، التاني يخدم. ومع `podAntiAffinity` بنحاول نحطهم على نودز مختلفة.

**`maxUnavailable: 0`:** أثناء التحديث، البود الجديد لازم يبقى Ready قبل ما القديم يخرج. أبطأ، بس مفيش طلبات بتضيع.

**`preStop: sleep 5` + `terminationGracePeriodSeconds: 30`:** لما البود بيتوقف، الـ endpoint بيتشال من الـ Service الأول، وبعدها العملية بتقفل الاتصالات الجديدة وتخلّص اللي شغال. من غير الـ sleep ده في طلبات بتضيع في الفترة بين القرار والتنفيذ.

**الـ probes:**
- `/healthz` للـ liveness: العملية عايشة.
- `/readyz` للـ readiness: الداتابيز و Redis بيردوا. لو الداتابيز وقعت، البود يخرج من الـ endpoints من غير ما يتعمل له restart، لأن إعادة التشغيل مش بتحل مشكلة الداتابيز.

**الـ requests والـ limits:** الـ request هي اللي الـ scheduler بيحجزها والـ HPA بيحسب عليها. الـ limit هي السقف اللي الـ kubelet بيوقف عنده. لو حطيت request كبيرة من غير داعي، الـ HPA مش هيتفاعل لأن النسبة هتبقى دايمًا صغيرة.

---

## المرحلة 6: الـ frontend

nginx بيقدّم صفحة واحدة، والـ JS جواها بينادي `/api/tasks` على نفس الدومين، فالـ ingress بيوزّع الطلبات: `/api` للـ API و`/` للواجهة. مفيش CORS ولا دومين تاني.

---

## المرحلة 7: Services و DNS

**ليه Service؟** البودات بتتولد وتموت وعناوينها بتتغير. الـ Service بيدي اسم ثابت (`api`, `postgres`, `redis`) وعنوان IP ثابت، والـ kube-proxy بيوزّع على البودات الجاهزة بس (readiness هي اللي بتحدد مين جاهز).

**DNS:** جوه الـ namespace، الاسم `api` بيكفي. من namespace تاني، الاسم الكامل `api.orderflow.svc.cluster.local`.

**اتأكد:**
```bash
kubectl -n orderflow run dns-test --rm -i --restart=Never --image=busybox:1.36 -- nslookup api
kubectl -n orderflow get endpoints api        # لازم يظهر البودات الجاهزة
```

---

## المرحلة 8: Ingress

**ليه؟** عشان توصّل ترافيك من بره الكلاستر لخدمات جواه من غير ما تفتح Service من نوع NodePort أو LoadBalancer لكل تطبيق. الـ ingress-nginx بيقرأ الـ Ingress resource ويبني إعداداته.

**إيه اللي بيحصل تحت؟** الـ controller بيشتغل بـ hostPort 80/443 على النود اللي عليها label `ingress-ready=true` (في kind ده الـ control-plane). الـ kind بيوصّل بورت 80 من جهازك لبورت 80 جوه النود.

**اتأكد:**
```bash
curl -s -H 'Host: orderflow.local' http://localhost/healthz
kubectl -n orderflow describe ingress orderflow
```

---

## المرحلة 9: الأمان — ServiceAccounts و RBAC و NetworkPolicy

**ServiceAccount:** كل بود بياخد هوية. الـ API عنده `automountServiceAccountToken: false`، يعني مفيش token جوّه البود خالص، فمش قادر يكلم الـ API server حتى لو حد اخترقه.

**الـ janitor** هو الحاجة الوحيدة اللي بتكلم الـ API server. عنده ServiceAccount لوحده و Role مسموح له فيها `get/list/delete` على `pods` و`jobs` بس. مفيش secrets، مفيش deployments، ومفيش ClusterRole (يعني الـ namespace بس).

**اتأكد بالرفض مش بالقراءة:**
```bash
kubectl auth can-i delete pods        --as=system:serviceaccount:orderflow:janitor -n orderflow   # yes
kubectl auth can-i delete deployments --as=system:serviceaccount:orderflow:janitor -n orderflow   # no
kubectl auth can-i get secrets        --as=system:serviceaccount:orderflow:janitor -n orderflow   # no
kubectl auth can-i list pods          --as=system:serviceaccount:orderflow:api     -n orderflow   # no
```

**NetworkPolicy:** أول policy بتعمل default-deny لكل ingress في الـ namespace. بعدها بنسمح بحاجات محددة:
- من namespace الـ ingress-nginx على بورت 8080 للـ api والـ frontend.
- من بودات الـ api على 5432 للـ postgres، وعلى 6379 للـ redis.

من غير الـ default-deny، باقي الـ policies بتبقى بلا معنى لأن كل حاجة مسموحة أصلًا.

**اتأكد:**
```bash
kubectl -n default run t --rm -i --restart=Never --image=busybox:1.36 -- \
  sh -c 'nc -w 3 api.orderflow.svc.cluster.local 80; nc -w 3 postgres.orderflow.svc.cluster.local 5432'
```
الأول بيرد، والتاني بيعلّق (timeout) لأن الـ policy رافضة.

---

## المرحلة 10: HPA

**إيه اللي بيقيسه؟** نسبة استخدام الـ CPU من الـ request مش من الـ limit. عندنا request = 100m والهدف 60%، يعني البود بيتكرر لما يستهلك حوالي 60m.

**محتاج metrics-server** (بنركّبه في السكربت) لأنه هو اللي بيجمع الأرقام من الـ kubelet وبيقدّمها في `metrics.k8s.io`.

**إيه اللي بيحصل تحت؟** كل 15 ثانية الـ HPA بيقرأ المتوسط، ويحسب `desiredReplicas = ceil(current * currentUtilization / target)`. عندنا `behavior` بتخلي الزيادة سريعة والنقص بطيء (120 ثانية) عشان ميحصلش flapping.

**اتأكد:**
```bash
kubectl -n orderflow get hpa api -w
kubectl -n orderflow run load --image=busybox:1.36 --restart=Never --command -- \
  sh -c 'for i in 1 2 3 4; do (while true; do wget -q -O /dev/null "http://api/api/fib?n=32"; done) & done; wait'
```

---

## المرحلة 11: PDB و anti-affinity

**PodDisruptionBudget:** بيمنع الـ voluntary disruption (زي `kubectl drain` وقت تحديث النود) إنها تاخد كل الـ replicas مرة واحدة. `minAvailable: 1` معناه لازم يفضل واحد شغال.

**Anti-affinity:** `preferred` مش `required`، يعني بنحاول نوزّع البودات على نودز مختلفة، لكن مش هنمنع التشغيل لو مش ممكن. في كلاستر 3 نودز ده بيفرق فعليًا.

---

## المرحلة 12: janitor CronJob

بيشتغل كل 15 دقيقة وبيمسح البودات اللي خلصت (`Succeeded`) عشان الـ namespace ميزحمش. مثال بسيط، بس هو الحاجة الوحيدة اللي بتستخدم الـ RBAC.

```bash
kubectl -n orderflow create job janitor-manual --from=cronjob/janitor
kubectl -n orderflow logs job/janitor-manual
```

---

## المرحلة 13: الباك أب والاسترجاع

`db-backup` CronJob بياخد `pg_dump` بصيغة custom ويحفظه على PVC اسمه `backups`. و`db-restore` Job موجود في الشارت بس مش في التركيب العادي (`restore.enabled: false`)؛ بيتولّد ويتطبق لما انت تحتاجه. كده مفيش أي object شغال في الكلاستر يقدر يسترجع داتا بالغلط.

**الاسترجاع:**

```bash
kubectl -n orderflow create job backup-manual --from=cronjob/db-backup
kubectl -n orderflow logs -f job/backup-manual
helm template orderflow chart/orderflow -f chart/orderflow/values-kind.yaml \
  --set restore.enabled=true --show-only templates/restore-job.yaml | kubectl -n orderflow apply -f -
kubectl -n orderflow logs -f job/db-restore
```

الـ CI بيعمل الاختبار كامل: بيعمل task، بياخد باك أب، بيفضي الجدول، بيسترجع، وبيتأكد إن الصف رجع. ده أهم من إن الملف موجود.

---

## المرحلة 14: تشغيل المشروع

```bash
make lint     # كشف أخطاء الـ YAML قبل أي كلاستر
make up       # يبني الصور، يعمل كلاستر kind، يركّب metrics-server و ingress، يطبق k8s/
make proof    # الاختبارات كلها، والنتيجة في docs/proof/
make down
```

---

## المرحلة 15: أسئلة الانترفيو وإجاباتها

**إيه الفرق بين Deployment و StatefulSet؟**
الـ Deployment للـ stateless: البودات متبدلة وأسماؤها عشوائية. الـ StatefulSet للـ stateful: اسم ثابت، ترتيب في التشغيل، وvolume لكل replica بيفضل مربوط بيها.

**liveness و readiness الفرق؟**
liveness: هل أعيد تشغيل الكونتينر؟ readiness: هل أبعته ترافيك؟ لو الداتابيز وقعت، الـ readiness بس هي اللي بتتأثر — إعادة التشغيل مش بتحل مشكلة برّه التطبيق.

**الـ HPA بيقيس إيه بالظبط؟**
استهلاك الـ CPU كنسبة من الـ request. لو الـ requests مش مضبوطة، الأرقام كلها تبقى غلط.

**ليه `maxUnavailable: 0`؟**
عشان البود الجديد يبقى جاهز قبل ما القديم يخرج، فالخدمة متقلش عن العدد الحالي أبدًا.

**إزاي قتل بود مش بيضيّع طلبات؟**
أكتر من replica + readiness + `preStop` بيأخر إغلاق العملية لحد ما الـ endpoint يتشال + `SIGTERM` بيخلّص اللي شغال. والـ CI بيعدّ الطلبات الفاشلة ويتأكد إنها صفر.

**إيه فايدة NetworkPolicy لو عندي Service؟**
الـ Service بتحدد مين بيتكلم، الـ NetworkPolicy بتحدد مين مسموح له أصلًا يوصل للبود على مستوى الشبكة. الاتنين مش بديل لبعض.

**ليه الـ janitor عنده ServiceAccount لوحده؟**
لأنه الحاجة الوحيدة اللي بتكلم الـ API server. أقل صلاحية ممكنة: pods و jobs في namespace واحد. والباقي بيشتغل من غير token أصلًا.

**إيه اللي مش موجود في المشروع؟**
EKS، TLS، إدارة أسرار حقيقية، نسخ احتياطي مع replication، وGitOps وmonitoring. مكتوبة في الـ README كحدود مش كإنجازات.
