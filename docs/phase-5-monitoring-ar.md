# المرحلة 5: المراقبة (Prometheus و Grafana و Alertmanager)

المراحل اللي فاتت كلها بتجاوب على سؤال "هو شغال دلوقتي؟". المرحلة دي بتجاوب على سؤالين تانيين: "هو كان شغال امبارح الساعة كام؟" و"لو وقع، مين اللي هيعرف؟".

من غير مراقبة، أي مشكلة بتتعرف من حد بيشتكي. ومع المراقبة، المشكلة بتتعرف من رقم عدّى حد معيّن، أو من alert وصلك وانت نايم.

## المكوّنات

| الحاجة | دورها |
|---|---|
| Prometheus | بيسحب الأرقام من التطبيق كل 15 ثانية ويخزّنها |
| Alertmanager | بياخد الـ alerts من Prometheus، ويقرر يبعت لمين وإمتى، ويعمل silencing |
| Grafana | بيقرأ من Prometheus ويرسم |
| Prometheus Operator | هو اللي بيدير Prometheus نفسه، وبيعرف يقرأ `ServiceMonitor` و`PrometheusRule` |
| kube-state-metrics | بيحوّل حالة الـ Kubernetes objects (عدد النسخ، حالة الـ pods) لأرقام Prometheus |

الـ `kube-prometheus-stack` هو chart واحد بيركّب الخمسة دول مع بعض. النسخة المثبّتة في الريبو: `96.9.1`.

## إزاي التطبيق بيتعرّف لـ Prometheus

فيه طريقتين: إما Prometheus يبقى عنده إعدادات مكتوبة باليد، أو الـ Operator يقرأ objects من نوع `ServiceMonitor`. التاني هو الصح في Kubernetes: الإعداد بقى object ليه namespace وليه labels، وبيتعمل review زي أي حاجة تانية.

`ServiceMonitor` بيقول: "دوّر على Services فيها اللابل `app: api-metrics` في الـ namespace `orderflow`، واسحب من البورت اللي اسمه `metrics` المسار `/metrics` كل 15 ثانية".

والتطبيق نفسه بقى عنده `/metrics` بيرجّع النص اللي Prometheus بيفهمه:

```
orderflow_http_requests_total{method="GET",route="/api/tasks",status="200"} 42
orderflow_http_request_duration_seconds_sum 12.5
orderflow_http_request_duration_seconds_count 380
orderflow_cache_lookups_total{result="hit"} 210
```

الأرقام دي مكتوبة في `app/api/src/server.js` من غير أي مكتبة. الحاجة المهمة فيها إن الـ `route` اسم ثابت مش المسار الحقيقي: لو حطينا `/api/tasks/1234`، كل task في الداتابيز هيبقى time series لوحده، وده اسمه **cardinality explosion** وهو أشهر طريقة لقتل Prometheus.

## حاجتين في التصميم تستحق الشرح

**الـ Service التاني للـ metrics.** الـ Service الأساسي بتاع الـ API بيشيل الـ pods اللي مش Ready، وده صح للترافيك. بس للمراقبة غلط: pod الداتابيز عنده بايظة هو بالظبط اللي عايزين نشوف أرقامه. علشان كده فيه Service تاني اسمه `api-metrics` عليه `publishNotReadyAddresses: true`، فبيفضل في قائمة الـ endpoints حتى وهو مش Ready. من غير الحتة دي، أول ما الداتابيز تقع الـ scraping بيقف، والأرقام بتختفي بدل ما تقول إن فيه مشكلة.

**`serviceMonitorSelectorNilUsesHelmValues: false`.** الافتراضي إن Prometheus بيقرأ الـ `ServiceMonitor` اللي عليها نفس لابل الـ Helm release بس. ده بيخلي أول واحد يضيف ServiceMonitor باليد يقعد ساعة يسأل ليه مش شغال. في الـ values بتاعتنا الاختيار ده مقفول، فأي `ServiceMonitor` في الكلاستر بيتقرأ. مقبول هنا لأن الكلاستر كله بيتحكم فيه الريبو.

## الـ alerts

فيه تنبيهين في `platform/monitoring/prometheusrule.yaml`:

**`OrderflowApiHighErrorRate`**: نسبة الـ 5xx أعلى من 20% لمدة دقيقة. ده تنبيه على **العَرَض** (المستخدمين بيشوفوا errors) مش على السبب.

**`OrderflowApiDown`**: Prometheus مش قادر يعمل scrape لـ pod من الـ API لمدة دقيقة. ده تنبيه على **السبب**.

الاتنين مش بيفلتروا على لابل `job`، لأن أسماء الـ metrics دي موجودة على التطبيق ده بس، والفلترة على لابل الـ Operator هو اللي بيولّده بنفسه سبب شائع لتنبيه ما بيضربش أبدًا.

`for: 1m` مش تفصيلة: من غيره، أي ثانية فيها errors بتعمل إشعار، والـ alert fatigue بيخلي الناس تسكّت التنبيهات كلها.

**مفيش receivers.** Alertmanager شغال، والتنبيه بيوصله ويتسجل، بس مفيش Slack ولا PagerDuty ولا إيميل متظبط. ده مقصود: أي credentials لدت هتكون في الكلاستر أو في git، والمرحلة دي بتثبت إن التنبيه بيضرب ويوصل. في شغل حقيقي، ده المكان اللي بيتحط فيه الـ receiver.

## الاختبار اللي بيثبت إنه شغال

الـ job بتاع `monitoring-proof.sh` بيعمل الآتي:

1. بيركّب التطبيق زي باقي المراحل، وبعدين يركّب `kube-prometheus-stack`.
2. بيتأكد إن Prometheus بيسحب من الاتنين pods: `sum(up{namespace="orderflow"}) = 2`.
3. بيفتح Grafana بالـ API وبيتأكد إن الـ dashboard اتحمّل من الـ ConfigMap (مش من الـ UI)، وإن الـ datasource بيرجّع داتا فعلية.
4. **بيكسر الحاجة عن قصد**: بيوقف الـ postgres (`scale --replicas=0`)، وبعدين يبعت كتابات للـ API من port-forward على pod مباشرة. كل كتابة بترجع 500 لأن الداتابيز مش موجودة.
5. بيستنى الـ rule يبقى `firing`، وبعدين يتأكد إن التنبيه وصل Alertmanager من الـ API بتاعه.
6. بيرجّع الـ postgres، وبيستنى الـ rule يبقى `inactive` تاني.

النقطة 4 مهمة: الـ port-forward على pod مش على Service، لأن الـ pod بيبقى NotReady وقت الأعطال، والـ Service بيبعته بعيد. إحنا عايزين نولّد errors، مش نوصّل ترافيك.

## الأوامر

```bash
# التركيب
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --version 96.9.1 -n monitoring --create-namespace -f platform/monitoring/values.yaml

# الخروج عن التطبيق وإضافته للمراقبة
kubectl apply -f platform/monitoring/servicemonitor.yaml
kubectl apply -f platform/monitoring/prometheusrule.yaml
kubectl apply -f platform/monitoring/grafana-dashboard.yaml

# المتابعة
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093:9093

# التنبيهات اللي شغالة دلوقتي
curl -s localhost:9090/api/v1/rules | jq '.data.groups[].rules[] | {name, state}'
curl -s localhost:9093/api/v2/alerts | jq '.[].labels.alertname'
```

## أسئلة الانترفيو

**إيه الفرق بين Prometheus و Grafana؟**
Prometheus بيسحب ويخزّن ويقيّم الـ rules. Grafana مابيخزّنش حاجة؛ بيرسم وبيستعلم من مصدر بيانات (Prometheus هنا، ويمكن Loki أو غيره). ممكن تعمل تنبيه في Grafana، لكن Prometheus هو اللي بيعرف الحالة.

**push ولا pull؟**
Prometheus بيسحب (pull). الفايدة: الكلاستر مش محتاج credentials تطلع بره، و`up` بيبقى مقياس مجاني لإن الهدف موجود. العيب: الأهداف لازم تكون قابلة للوصول من Prometheus، وده بيفشل مع batch jobs قصيرة العمر — ولها pushgateway.

**إيه اللي يحصل لو Prometheus نفسه وقع؟**
مفيش داتا ومفيش تنبيهات، ومحدش هيعرف إن فيه مشكلة. علشان كده في الإنتاج بتشغّل نسختين (replicas) أو Prometheus مُدار، وفيه alert على `absent(up)` من بره النظام نفسه.

**إزاي تعمل alert على حاجة مش موجودة أصلًا؟**
`absent()` أو `absent_over_time()`. مثال: `absent(up{job="x"})` بيضرب لما الـ target يختفي تمامًا، وده اللي `up == 0` مابيغطيهوش.

**ليه `rate(...[5m])` و`[1m]` في نفس الملف؟**
الـ `rate` محتاج على الأقل عينتين. نافذة قصيرة = استجابة أسرع وضوضاء أكتر. في التنبيهات عادة 1m للحرج و5m للاتجاهات.

**إيه `recording rule`؟**
استعلام محسوب مقدمًا ومخزّن كـ metric جديد. بيرخّص الاستعلامات الغالية، وبيخلي الـ dashboards أسرع. مش مستخدم هنا لأن الأرقام بسيطة، وفي الإنتاج بيبدأ يبقى ضروري مع كبر عدد الـ series.

**إزاي تمنع تنبيه واحد يعمل 200 إشعار؟**
`group_by` و`group_interval` في Alertmanager، و`inhibition` (مثلًا لو الـ API كله واقع، مش محتاج تنبيه على كل endpoint)، و`for` في الـ rule.
