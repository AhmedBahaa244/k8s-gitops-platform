# المرحلة 6: شهادة TLS وباك أب بره الكلاستر

المراحل اللي فاتت سابت حاجتين مفتوحتين: الترافيك كله HTTP، والباك أب كله جوه الكلاستر. الاتنين مشاكل حقيقية:

- من غير TLS، أي حد على الشبكة بيشوف الباسورد في الـ request.
- الباك أب على PVC جوه نفس الكلاستر: لو الكلاستر نفسه ضاع (أو الـ namespace اتمسح)، الباك أب بيضيع معاه.

## الجزء الأول: TLS بـ cert-manager

الشهادة اليدوية مشكلة تشغيلية: حد لازم يفتكر تاريخ الانتهاء، ويجدد، ويوزّع. cert-manager بيحوّل ده لـ objects في Kubernetes.

| الحاجة | دورها |
|---|---|
| `ClusterIssuer` | مين اللي بيصدر الشهادات، وبأي طريقة (selfSigned، CA، Let's Encrypt) |
| `Certificate` | الطلب: إيه الأسماء المطلوبة، وفين المفتاح يتحفظ |
| `Secret` | الناتج: `tls.crt` و`tls.key` و`ca.crt` |
| ingress-shim | cert-manager بيقرا الـ Ingress اللي عليه annotation ويعمل `Certificate` لوحده |

في المشروع: `Ingress` عليه `cert-manager.io/cluster-issuer: orderflow-selfsigned`، و`spec.tls` بيشير لـ Secret اسمه `orderflow-tls`. مش مطلوب من حد يعمل حاجة تانية.

**ليه self-signed وليس Let's Encrypt؟** لأن الكلاستر مالوش DNS عام، وACME محتاج الكلاستر يجاوب على تحدي من الإنترنت. الشغل الحقيقي هنا هو المكنة: issuer، طلب، تجديد، وSecret الـ ingress بيستخدمه. التبديل لـ Let's Encrypt بيبقى تغيير سطرين: نوع الـ issuer و`email`.

الاختبار مش "الملف موجود": الـ proof بيستنى `Certificate` تبقى `Ready`، وبعدين يعمل `curl --cacert` على بورت 443 في الـ ingress controller. `--cacert` بمعنى إن curl بيتحقق من السلسلة ومن اسم الهوست، فالطلب بينجح بس لو الشهادة اللي الـ ingress بيقدمها هي اللي cert-manager عملها.

وبيسأل كمان على HTTP العادي. الرد بقى **308 تحويل لـ HTTPS**، لأن ingress-nginx بيفعّل الـ ssl-redirect أول ما الـ Ingress يبقى فيه TLS. ده السلوك المطلوب: البورت القديم شغال، بس بيرفض يخدم أي حاجة بدون تشفير.

## الجزء الثاني: الباك أب بره الكلاستر

`scripts/backup-offsite.sh` بيعمل أربع حاجات:

```bash
scripts/backup-offsite.sh backup          # pg_dump من جوه الـ pod، والناتج بيتكتب على جهازك
scripts/backup-offsite.sh prune           # يحتفظ بأحدث 3 ويمسح الباقي
scripts/backup-offsite.sh verify-restore  # يرجّع أحدث dump في داتابيز مؤقتة ويقيس الوقت
scripts/backup-offsite.sh list
```

**ليه `pg_dump` مش نسخة من الـ volume؟** لأن نسخة الـ volume بتخليك محتاج نفس إصدار PostgreSQL ونفس طريقة التشغيل. الـ dump صيغة منطقية: بيتقرا في أي نسخة قريبة، وبيتحقق منه بـ `pg_restore --list` قبل ما تعتبره باك أب.

**التحقق مهم أكتر من النسخ.** السكربت بعد كل dump بيرجّعه لـ `pg_restore --list`، ولو الملف مقطوع أو ناقص بيفشل. الفكرة: باك أب ما اتجربش استرجاعه هو فرضية، مش باك أب.

### RPO و RTO بالأرقام

- **RPO (كم داتا ممكن تخسر):** بيتحدد بجدولة النسخ. لو النسخ كل 24 ساعة، أسوأ حالة تفقد 24 ساعة. النسخة نفسها بتاخد ثواني (الرقم مطبوع في الـ transcript)، فالجدولة ممكن تبقى كل ساعة لو ده مطلوب. الأهم إن ده قرار مكتوب مش صدفة.
- **RTO (كام وقت ترجع):** الرقم اللي بيطلع من `verify-restore` هو الوقت الفعلي لاسترجاع الـ dump في داتابيز جديدة على نفس الكلاستر. الـ proof بيطبعه بدل ما يقول "سريع".

الرقمين دول بيتقاسوا في كل تشغيل، واللي بيتغير فيهم بيبان في الـ transcript.

وفي حاجة أخيرة في الاختبار: قبل ما ياخد النسخة بيكتب صف في الداتابيز عن طريق الـ HTTPS نفسه، وبعد الاسترجاع بيدوّر على الصف ده بالاسم. ليه؟ لأن استرجاع داتابيز فاضية بيعدّي في أي وقت وبيفشل في إثبات أي حاجة. الاختبار بيثبت إن الصف اللي كان موجود قبل النسخة موجود بعد الاسترجاع في داتابيز تانية.

### الـ retention

`KEEP=3` معناها آخر 3 نسخ بس. السبب: النسخ من غير retention بتاكل المساحة لحد ما توقف. في الشغل الحقيقي بيتحط كمان نسخة شهرية أو أسبوعية بره الدورة دي (grandfather-father-son)، والـ lifecycle policy بتاعة الـ object storage هي اللي بتعملها.

## الأوامر

```bash
# التركيب
helm repo add jetstack https://charts.jetstack.io
helm upgrade --install cert-manager jetstack/cert-manager --version v1.22.0 \
  -n cert-manager --create-namespace -f platform/cert-manager/values.yaml
kubectl apply -f platform/cert-manager/issuer.yaml

# تشغيل TLS على نفس التطبيق
helm upgrade orderflow chart/orderflow -n orderflow -f chart/orderflow/values-kind.yaml \
  --set ingress.tls.enabled=true --set ingress.tls.clusterIssuer=orderflow-selfsigned

# المتابعة
kubectl -n orderflow get certificate,secret
kubectl -n orderflow describe certificate orderflow-tls
```

## أسئلة الانترفيو

**إيه الفرق بين ClusterIssuer وIssuer؟**
`Issuer` بيشتغل في namespace واحد بس ويصدر لموارد نفس الـ namespace. `ClusterIssuer` على مستوى الكلاستر، وأي `Certificate` في أي namespace يقدر يستخدمه.

**cert-manager بيجدد إمتى؟**
قبل الانتهاء بثلث مدة الشهادة افتراضيًا (30 يوم لشهادة 90 يوم)، وبيحدّث الـ Secret. الـ ingress controller بيراقب الـ Secret فبياخد الشهادة الجديدة من غير restart.

**إيه اللي يحصل لو cert-manager وقع؟**
الشهادات الموجودة بتفضل شغالة لحد ما تنتهي. اللي بيقف هو الإصدار والتجديد — يعني مشكلة بتظهر بعد أسابيع، مش في نفس اللحظة. علشان كده فيه alert على `certmanager_certificate_expiration_timestamp_seconds`.

**ليه `tls.crt` مش كفاية للتحقق؟**
لأن التحقق محتاج سلسلة الشهادات كلها لحد جذر موثوق. `ca.crt` هو الجذر؛ من غيره العميل مش عارف مين اللي وقّع.

**إزاي تختبر إن الباك أب شغال فعلاً؟**
بترجّعه. أي حاجة أقل من استرجاع حقيقي (في داتابيز منفصلة) هي تخمين. الأفضل: النسخ اليومي بيتحقق منه آليًا، ومرة كل فترة استرجاع كامل على بيئة منفصلة.

**إيه الفرق بين backup وDR؟**
الـ backup نسخة من الداتا. الـ DR خطة: مين بيعمل إيه، في كام وقت، والـ RPO/RTO المتفق عليهم. النسخة من غير خطة ورقم RTO هي ملف على قرص.
