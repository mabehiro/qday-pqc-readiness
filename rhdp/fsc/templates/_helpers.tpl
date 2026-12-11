{{- define "qday.repoURL" -}}
{{- .Values.repo.url | default .Values.gitops.repoURL -}}
{{- end -}}
{{- define "qday.revision" -}}
{{- .Values.repo.revision | default .Values.gitops.revision | default "main" -}}
{{- end -}}
{{- define "qday.labels" -}}
app.kubernetes.io/name: qday
app.kubernetes.io/part-of: qday-pqc-demo
{{- end -}}
