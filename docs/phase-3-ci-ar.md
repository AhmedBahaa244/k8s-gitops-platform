# المرحلة 3: الـ CI بيفحص الصور والملفات

الـ pipeline قبل كده كان بيجاوب على سؤال واحد: "الكلام شغال؟" (الـ proof). المرحلة دي بتضيف سؤالين:

1. هل الصور فيها ثغرات معروفة؟
2. هل الـ YAML نفسه مكتوب صح؟

## 1. yamllint

**ليه؟** kubeconform بيتأكد إن الـ YAML مطابق لسكيما Kubernetes، لكنه مش بيهتم بأسلوب الملف نفسه: مسافات غلط، `true` مكتوبة `yes`، سطر طويل جدًا، تعليق ملزوق. المشاكل دي مش بتكسر الكلاستر، لكنها بتخلي الـ diff مليان ضوضاء وبتخبي الأخطاء الحقيقية.

**إيه اللي بيحصل تحت؟** yamllint بيقرأ الملف كـ YAML ويطبق قواعد (rules). عندنا ملف إعداد `.yamllint.yaml` بيخفف شوية قواعد مش مناسبة للملفات المولّدة (طول السطر، بداية المستند).

**ملاحظة مهمة:** ملفات `chart/orderflow/templates/` فيها Go templates، مش YAML خالص، فمش بتتفحص. اللي بيتفحص هو **الناتج** بعد `helm template`، وده الصح: ده اللي بيروح للكلاستر فعلًا.

```bash
yamllint -c .yamllint.yaml .github/workflows/ chart/orderflow/values.yaml platform/
helm template orderflow chart/orderflow -f chart/orderflow/values-kind.yaml | yamllint -c .yamllint.yaml -
```

## 2. Trivy

**ليه؟** الـ image بتتبني على `node:24-alpine` و`nginx:1.27-alpine`. الثغرات في الـ base image بتتصلح كل فترة، ولو انت مش بتفحص، مش هتعرف إن اللي شغال عندك فيه ثغرة معروفة.

**إيه اللي بيحصل تحت؟** Trivy بينزّل الـ image، بيقرأ قائمة الحزم فيها، ويقارنها بقاعدة بيانات الثغرات. النتيجة: CVE، الخطورة، والحل المتاح لو موجود.

**القرار اللي في الـ pipeline:**

- التقرير الكامل (HIGH وCRITICAL) بيتحفظ كـ artifact وبيظهر في ملخص الـ job، ومش بيفشل الـ build.
- الـ **بوابة** بتفشل بس على ثغرة **CRITICAL وليها حل** (`--ignore-unfixed`). يعني مفيش فشل بسبب ثغرة لسه مفيش فيها patch من الـ upstream.

**ليه مش بنفشل على كل حاجة؟** لأن الـ base images فيها CVEs كتير بدون حل، ولو الـ pipeline فشل على كل واحدة، الفريق هيقفل الفحص أو هيبدأ يتجاهله. القاعدة اللي بتشتغل هي اللي بتفصل بين "خطر وعندك حل" و"خطر ومفيش حل".

```bash
trivy image --severity HIGH,CRITICAL --ignore-unfixed orderflow/api:scan
trivy image --severity CRITICAL --ignore-unfixed --exit-code 1 orderflow/api:scan
```

## 3. الشكل النهائي للـ pipeline

```
validate  →  proof  →  scan  →  publish (main only)
```

- **validate**: yamllint، helm lint، kubeconform على الناتج، فحص الـ JS والـ shell، ورفض أي Secret في الريبو.
- **proof**: كلاستر حقيقي وسبع... تسع تأكيدات.
- **scan**: Trivy على الصورتين، تقرير + بوابة على CRITICAL.
- **publish**: بناء ودفع الصور وتحديث الـ tag في `values.yaml`، وبعدها `helm upgrade` هو اللي بينشر.

## أسئلة الانترفيو

**إيه الفرق بين SAST و SCA و image scanning؟**
SAST بيقرأ الكود بتاعك، SCA بيقرأ المكتبات اللي بتستخدمها، والـ image scanning بيقرأ الطبقات اللي في الصورة (نظام التشغيل + المكتبات). Trivy هنا بيعمل النوع التالت.

**ليه `--ignore-unfixed`؟**
لأن ثغرة ملهاش patch مش قرارك، وأنت مش قادر تعملها fix. اللي تقدر تعمله إنك تعرفها وتوثقها. البوابة بتفشل على اللي ليه حل.

**إزاي تمنع صورة فيها ثغرة من الوصول للكلاستر؟**
بـ admission controller زي Kyverno أو OPA Gatekeeper يرفض الصور اللي مش متوقعة أو اللي مش متفحوصة. الـ CI بيمنع الدخول للـ registry، والـ admission بيمنع التشغيل.

**إيه اللي يخلي الـ pipeline سريع؟**
إن الـ scan يشتغل بالتوازي مع الـ proof (jobs منفصلة)، وإن الـ publish يستنى الاتنين. عندنا `needs: [proof, scan]`.
