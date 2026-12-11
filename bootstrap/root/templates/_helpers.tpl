{{- define "root.exclude" -}}
{app.yaml,values.yaml,values-*.yaml,*.{{ ternary "talos" "k3s" (eq .Values.cluster "k3s") }}.yaml}
{{- end -}}
