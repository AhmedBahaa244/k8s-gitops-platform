# المرحلة 1: تحصين الكلاستر

المرحلة دي مش بتضيف ميزة جديدة، بتضيف حدود. كل حاجة هنا بتخلّي الكلاستر يرفض الغلط بدل ما يكتشفه بعدين.

## 1. ResourceQuota

**ليه؟** الـ namespace من غير سقف ممكن ياكل الكلاستر كله. لو بود واحد عايز 8 CPUs، الـ scheduler هيحاول يلاقيله مكان وياخده من مشاريع تانية.

**إيه اللي بيحصل تحت؟** الـ ResourceQuota بتتحسب في الـ API server وقت الإنشاء. لو البود الجديد يخلي الإجمالي يعدّي السقف، الطلب بيترفض فورًا برسالة `exceeded quota`، مش بيوصل للـ scheduler أصلًا.

**اللي عندنا:** 4 CPUs و4Gi requests، 8 CPUs و8Gi limits، 30 بود، 6 volumes.

**اتأكد:**
```bash
kubectl -n orderflow get resourcequota orderflow -o yaml
kubectl -n orderflow describe resourcequota orderflow
```

## 2. LimitRange

**ليه؟** الـ ResourceQuota محتاجة كل بود يعلن requests و limits، وإلا الحساب مستحيل. الـ LimitRange بتدي القيم الافتراضية لأي بود مش معلن، وبتمنع أي كونتينر يعدّي حد أقصى معين.

**إيه اللي بيحصل تحت؟** الـ LimitRange بتتطبق في الـ admission: قبل ما البود يتخزن، القيم الناقصة بتتملى، ولو حد طلب أكتر من `max` الطلب بيترفض.

**اللي عندنا:** افتراضي 100m/128Mi للطلب و300m/256Mi للسقف، وأقصى حد 1 CPU و1Gi للكونتينر.

**اتأكد:**
```bash
kubectl -n orderflow run nolimits --image=busybox:1.36 --restart=Never -- sleep 30
kubectl -n orderflow get pod nolimits -o jsonpath='{.spec.containers[0].resources}'
```
هتلاقي القيم الافتراضية اتحطت لوحدها.

## 3. توزيع البودات: anti-affinity و topology spread

**ليه الاتنين؟** الـ anti-affinity بتقول "متجمعش النسخ على نفس النود"، والـ topology spread بتقول "خلّي الفرق بين النودز ما يعدّيش 1". الأولى قاعدة، والتانية توازن.

**إيه اللي بيحصل تحت؟** الاتنين بيتحسبوا في الـ scheduler. عندنا `preferred` و`ScheduleAnyway`، يعني محاولة مش شرط: لو مفيش مكان، البود بيتشغل برضه بدل ما يفضل Pending. في كلاستر 3 نودز ده بيفرق فعليًا في وقت التحديث.

**اتأكد:**
```bash
kubectl -n orderflow get pods -l app=api -o wide
```
البودات بتتوزع على نودز مختلفة.

## 4. تثبيت الصور بالـ digest

**ليه؟** الـ tag ممكن يتغيّر تحت رجليك: نفس الـ `postgres:17-alpine` ممكن يكون صورة تانية بكرة. الـ digest ثابت بالـ hash، فالصورة اللي اختبرتها هي اللي هتشتغل.

**إيه اللي بيحصل تحت؟** الـ kubelet بيسحب الصورة بالـ digest، مش بالـ tag، فمفيش مفاجآت وقت إعادة التشغيل.

**ملاحظة:** صورنا احنا (`api`, `frontend`) لسه بالـ tag، لأن الـ CI هو اللي بيبنيها وبيحدّث الـ tag في نفس الـ commit. الصور الخارجية هي اللي اتثبتت.

**اتأكد:**
```bash
grep -n 'image:' k8s/*.yaml
```

## 5. non-root في كل حاجة

كل كونتينر في المشروع بيشتغل بمستخدم غير root: الـ API بـ 10001، الواجهة بـ 101، Postgres وRedis بـ 999، والـ janitor بـ 10001. وكمان `allowPrivilegeEscalation: false` و`capabilities.drop: [ALL]` و`seccompProfile: RuntimeDefault`.

## 6. مراجعة Pod Security

الـ namespace كان `enforce-version: latest`، وده معناه "آخر نسخة عند الكلاستر" — يعني لو الكلاستر اتحدّث، السياسة ممكن تتغير من غير ما حد يلمس الريبو. اتثبتت على `v1.33` للـ enforce و warn و audit، فالسلوك ثابت ومعروف.

**اتأكد:**
```bash
kubectl get ns orderflow --show-labels
kubectl -n orderflow run rooty --image=busybox:1.36 --restart=Never --overrides='{"spec":{"securityContext":{"runAsUser":0}}}' -- sleep 5
```
الطلب التاني بيترفض: `violates PodSecurity "restricted"`.

## أسئلة الانترفيو

**الفرق بين ResourceQuota و LimitRange؟**
الـ Quota سقف على مستوى الـ namespace كله (مجموع كل البودات)، والـ LimitRange قواعد لكل كونتينر على حدة: قيم افتراضية وحد أقصى.

**ليه تثبّت الـ digest مش الـ tag؟**
الـ tag اسم قابل للتغيير، والـ digest هو الـ hash الفعلي للصورة. التثبيت بالـ digest بيخلي النشر قابل للتكرار (reproducible).

**إيه فايدة topology spread لو عندي anti-affinity؟**
الـ anti-affinity بتمنع التجمع، لكن مش بتضمن التوزيع المتساوي. الـ topology spread بتحدد أقصى فرق (maxSkew) بين النودز، فبتدي توازن فعلي.

**ليه `ScheduleAnyway` مش `DoNotSchedule`؟**
لأني عايز التطبيق يشتغل حتى لو التوزيع مش مثالي. `DoNotSchedule` معناها بودات Pending لو النودز مش كفاية، وده أسوأ من توزيع غير متساوي.
