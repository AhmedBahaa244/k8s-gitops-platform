# المرحلة 4: ArgoCD و GitOps

قبل المرحلة دي كان الـ CI بيعمل `helm upgrade` بنفسه. يعني اللي بيحصل في الكلاستر ناتج عن أمر شغّله الـ pipeline، ومفيش حاجة بتراقب بعد كده.

GitOps بيقلب ده: **git هو المصدر الوحيد**، والكلاستر بيمشي ورا git. مفيش حد بيعمل deploy؛ في controller جوه الكلاستر بيقرأ الريبو كل فترة، ولو لقى فرق بيرجّعه.

## المكوّنات

| الحاجة | دورها |
|---|---|
| `Application` | resource بيقول لـ ArgoCD: راقب الريبو ده، المسار ده، وانشره في الـ namespace ده |
| `repo-server` | بينزّل الريبو وبيشتغل `helm template` |
| `application-controller` | بيقارن الحالة اللي في git بالحالة في الكلاستر، وبيصلّح الفرق |
| `argocd-server` | الواجهة والـ API |
| `redis` | كاش لحالة التطبيقات |

## إيه اللي بيحصل تحت

1. `repo-server` بيعمل clone للريبو، وبيقرأ `chart/orderflow` بالقيم اللي في `values.yaml`.
2. بيعمل render، ويطلع قائمة الموارد المطلوبة.
3. `application-controller` بيقارنها بالموجود فعلًا (live state).
4. لو فيه فرق: `OutOfSync`، ولو `automated` مفعّل بيطبق الفرق.
5. لو حد مسح resource باليد: `selfHeal` بيرجّعه في دورة المزامنة اللي بعدها.

## الحاجات اللي لازم تتعمل صح

**`ignoreDifferences` على `/spec/replicas`.** الـ HPA هو اللي بيحدد عدد النسخ. لو ArgoCD شاف git بيقول 2 والكلاستر فيه 6، هيحاول يرجّعه 2، والـ HPA هيرجّعه 6، وهتفضل تتأرجح. الاستثناء ده بيقول: الحقل ده مش ملكك.

**الـ Secret مش في الـ chart.** ArgoCD بينشر الـ chart، والـ chart بيشير لـ Secret بالاسم. الـ Secret نفسه بيتعمل بـ `scripts/create-secret.sh`. لو حطيته في git، أي حد عنده الريبو عنده الباسورد.

**الصور.** `values.yaml` فيها صور GHCR. في الـ CI الصور موجودة على الـ runner بس، فالأبليكيشن بيتعمله patch بـ `valuesObject` بيشير للصور المحلية. ده تعديل على الـ Application في الكلاستر، مش على git.

**الـ Ingress في كلاستر الاختبار.** مفيش ingress controller في الكلاستر اللي بيشغل اختبار GitOps، فالأفضل إن الـ Ingress يتقفل في الـ patch (`ingress.enabled: false`) بدل ما يفضل resource معلّق من غير عنوان. الـ Ingress نفسه متجرّب من الأول للآخر في `scripts/proof.sh`.

## حاجتين ظهرت في أول تشغيل

أول تشغيل للـ job فشل، وده اللي اتعلمته:

**1. تثبيت ArgoCD بالطريقة العادية مش نافع.** الـ CRDs بتاعته كبيرة، و`kubectl apply` العادي بيحفظ نسخة من المانيفست في annotation اسمه `last-applied-configuration`، والـ annotation حده 256 كيلوبايت. الحل: `kubectl apply --server-side --force-conflicts`، اللي بيخلي الـ API server نفسه يحسب الفرق ومش محتاج الـ annotation.

**2. الـ Application بقى `Degraded` والسبب مش التطبيق.** الحالة كانت `Synced` بس `Degraded`، والرسالة `Caused by autoscaling/HorizontalPodAutoscaler:orderflow/api`. السبب إن ArgoCD بيقرأ شرط `ScalingActive` جوه الـ HPA، ولما مفيش metrics API بيبقى `False` بسبة `FailedGetResourceMetric`، فيترجمها `Degraded`. الحل: تثبيت metrics-server في نفس الـ job. الدرس: `Degraded` من ArgoCD معناه "resource جوه التطبيق حالته وحشة"، لازم تقرا `.status.resources` عشان تعرف مين.

الحاجة التانية اللي كانت هتضرب: ArgoCD بيعتبر أي `Ingress` من غير عنوان في `status.loadBalancer` حالته `Progressing`، وده بيسحب حالة التطبيق كله. في كلاستر مفيهوش load balancer الـ Ingress بيفضل `Progressing` للأبد، علشان كده بيتقفل في بيئة الاختبار دي بس.

**3. الـ PVC بتاع الـ backups.** الـ StorageClass بتاع kind بيربط الـ volume أول ما pod يستخدمه (WaitForFirstConsumer)، فالـ claim بيفضل `Pending` لوحده، وArgoCD بيقرا `Pending` كـ `Progressing` ويقعد يستنى للأبد. الحل مش إننا نتجاهل الحالة؛ الحل إننا نشغّل الـ backup Job مرة واحدة، فالـ volume يتربط، وكمان بنشوف إن الـ CronJob اللي ArgoCD نشره بيشتغل فعلًا.

**4. الـ restore Job المعلّق.** الـ Job ده كان `suspend: true` في الشارت، وArgoCD بيدّي الـ resource المعلّق حالة `Suspended`، والحالة دي بتسحب التطبيق كله معاها، فالأبليكيشن بيفضل `Suspended` للأبد. التغيير في التصميم: الـ Job خرج من التركيب العادي وبقى ورا `restore.enabled: false`، وبيتولّد بـ `helm template --show-only templates/restore-job.yaml` وقت الحاجة. ده أنضف من الأول: مفيش object في الكلاستر أصلًا يقدر يسترجع داتا بالغلط، مش object معلّق ممكن حد يفعّله.

الدرس المشترك في التلاتة: `Synced` مش معناها `Healthy`. المزامنة بتقول "الكلاستر مطابق لـ git"، والصحة بتقول "كل resource جوه التطبيق مبسوط". أول حاجة تعملها لما تلاقي `Progressing` أو `Degraded`: `kubectl -n argocd get application orderflow -o json` وشوف `.status.resources` — الـ resource اللي حالته مش `Healthy` هو الجواب.

## الأوامر

```bash
# تثبيت ArgoCD
kubectl create namespace argocd
kubectl apply --server-side --force-conflicts -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.7/manifests/install.yaml

# تسليم التطبيق (ده الحاجة الوحيدة اللي بتتعمل باليد)
kubectl apply -f gitops/application.yaml

# المتابعة
kubectl -n argocd get applications
kubectl -n argocd get application orderflow -o yaml | sed -n '/status:/,$p'
```

## الاختبار اللي بيثبت إنه شغال

```bash
kubectl -n orderflow delete svc api     # امسح حاجة باليد
kubectl -n orderflow get svc api        # مش موجودة
sleep 60
kubectl -n orderflow get svc api        # رجعت لوحدها
```

الـ CI بيعمل ده بالظبط: بيمسح الـ Service، وبيستنى لحد ما ArgoCD يرجّعه، ولو مرحعتش الـ job بيفشل.

## الفرق بين push و pull

- **CI/CD تقليدي (push):** الـ pipeline عنده credentials للكلاستر وبيطبق بنفسه.
- **GitOps (pull):** الـ pipeline بيكتب في git وخلاص. اللي جوه الكلاستر هو اللي بيسحب ويطبق.

الميزة: مفيش credentials للكلاستر بره الكلاستر، وكل تغيير في الكلاستر ليه commit. العيب: محتاج controller شغال، ووقت انتشار أطول شوية.

## أسئلة الانترفيو

**إيه الفرق بين ArgoCD و Flux؟**
الاتنين pull-based GitOps. ArgoCD عنده واجهة وApplication CRD ومفهوم app-of-apps، وبيقدر يعمل render لـ Helm/Kustomize/plain YAML على السيرفر. Flux مجموعة controllers منفصلة، وبيعمل reconcile لكل نوع لوحده، وده أنسب لو انت عايز تركّب الأجزاء بنفسك.

**ليه `ignoreDifferences` ضروري مع الـ HPA؟**
لأن الاتنين بيكتبوا في نفس الحقل (`spec.replicas`). من غير استثناء، كل واحد هيصلّح التاني، والنتيجة تأرجح مستمر.

**إيه اللي يحصل لو الـ repo-server وقع؟**
التطبيقات الموجودة بتفضل شغالة. اللي بيقف هو المزامنة: مفيش تحديث ولا إصلاح drift لحد ما يرجع.

**إزاي تعمل rollback مع ArgoCD؟**
بـ `git revert` للـ commit اللي نشر التغيير، وArgoCD هيمشي وراه. أو من الواجهة لنسخة سابقة (history)، لكن الصح إن git يبقى هو الحقيقة.

**إزاي تمنع حد من إنه يعدل في الكلاستر باليد؟**
ماينفعش تمنعه تقنيًا بسهولة، لكن `selfHeal` بيرجّع التعديل، والـ drift بيبان في الواجهة. الأدق: RBAC يمنع الـ write لأي حد مش مسؤول، وadmission policies للحرج.
