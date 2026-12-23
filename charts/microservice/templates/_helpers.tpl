{{- define "microservice.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "microservice.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}{{- .Release.Name | trunc 63 | trimSuffix "-" -}}{{- else -}}{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}{{- end -}}
{{- end -}}
{{- end -}}

{{- define "microservice.selectorLabels" -}}
app.kubernetes.io/name: {{ include "microservice.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "microservice.labels" -}}
{{ include "microservice.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/part-of: smart-hospital-platform
{{- end -}}

{{- define "microservice.image" -}}
{{- if .Values.image.digest -}}
{{ .Values.image.repository }}@{{ .Values.image.digest }}
{{- else if .Values.image.tag -}}
{{ .Values.image.repository }}:{{ .Values.image.tag }}
{{- else -}}
{{- fail "image.digest or image.tag is required" -}}
{{- end -}}
{{- end -}}

{{- define "microservice.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{ default (include "microservice.fullname" .) .Values.serviceAccount.name }}
{{- else -}}
{{ default "default" .Values.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/* Pod template shared by the Deployment and the Rollout */}}
{{- define "microservice.podTemplate" -}}
{{- $preStop := int .Values.shutdown.preStopSleepSeconds }}
{{- $appStop := int .Values.shutdown.appShutdownTimeoutSeconds }}
{{- $grace := int .Values.shutdown.terminationGracePeriodSeconds }}
{{- if le $grace (add $preStop $appStop) }}
{{- fail (printf "shutdown.terminationGracePeriodSeconds (%d) must be greater than shutdown.preStopSleepSeconds (%d) + shutdown.appShutdownTimeoutSeconds (%d)" $grace $preStop $appStop) }}
{{- end }}
{{- /* The native sleep action needs Kubernetes 1.30+; older clusters get the annotation instead of a silent drop. */}}
{{- $sleepSupported := semverCompare ">=1.30-0" .Capabilities.KubeVersion.Version }}
{{- $preStopSkipped := and (gt $preStop 0) (not $sleepSupported) }}
metadata:
  labels:
    {{- include "microservice.selectorLabels" . | nindent 4 }}
    {{- if .Values.workloadIdentity.enabled }}
    azure.workload.identity/use: "true"
    {{- end }}
    {{- with .Values.podLabels }}{{ toYaml . | nindent 4 }}{{- end }}
  {{- if or .Values.config .Values.configFiles .Values.podAnnotations $preStopSkipped }}
  annotations:
    {{- if .Values.config }}
    checksum/config: {{ toYaml .Values.config | sha256sum }}
    {{- end }}
    {{- if .Values.configFiles }}
    checksum/config-files: {{ toYaml .Values.configFiles | sha256sum }}
    {{- end }}
    {{- with .Values.podAnnotations }}{{ toYaml . | nindent 4 }}{{- end }}
    {{- if $preStopSkipped }}
    shp.smart-hospital-platform/prestop-skipped: "kubernetes-below-1.30"
    {{- end }}
  {{- end }}
spec:
  serviceAccountName: {{ include "microservice.serviceAccountName" . }}
  terminationGracePeriodSeconds: {{ $grace }}
  # Azure Workload Identity reads its token from the automounted ServiceAccount volume, so it stays on while that
  # feature is enabled. The Keycloak assertion below comes from a projected volume and works either way.
  automountServiceAccountToken: {{ .Values.workloadIdentity.enabled }}
  securityContext:
    {{- toYaml .Values.podSecurityContext | nindent 4 }}
  containers:
    - name: app
      image: {{ include "microservice.image" . | quote }}
      imagePullPolicy: {{ .Values.image.pullPolicy }}
      ports:
        - { name: http, containerPort: {{ .Values.containerPort }} }
      env:
        - { name: SERVER_PORT, value: {{ .Values.containerPort | quote }} }   # Spring Boot reads it directly
        {{- range $k, $v := .Values.env }}
        - { name: {{ $k }}, value: {{ $v | quote }} }
        {{- end }}
        {{- range .Values.secretEnv }}
        - name: {{ .name }}
          valueFrom: { secretKeyRef: { name: {{ .secretName }}, key: {{ .key }} } }
        {{- end }}
        {{- if .Values.workloadIdentity.tokenAudience }}
        # IAM-02: the projected ServiceAccount token the service presents to Keycloak as its client assertion (RFC 7523).
        - { name: CLIENT_ASSERTION_FILE, value: {{ printf "%s/client-assertion.jwt" (trimSuffix "/" .Values.workloadIdentity.tokenPath) | quote }} }
        {{- end }}
      {{- if .Values.config }}
      envFrom:
        - configMapRef: { name: {{ include "microservice.fullname" . }} }
      {{- end }}
      startupProbe:
        httpGet: { path: {{ .Values.probes.readyPath }}, port: http }
        {{- toYaml .Values.probes.startup | nindent 8 }}
      readinessProbe:
        httpGet: { path: {{ .Values.probes.readyPath }}, port: http }
        {{- toYaml .Values.probes.readiness | nindent 8 }}
      livenessProbe:
        httpGet: { path: {{ .Values.probes.livePath }}, port: http }
        {{- toYaml .Values.probes.liveness | nindent 8 }}
      {{- if and (gt $preStop 0) $sleepSupported }}
      lifecycle:
        preStop:
          sleep: { seconds: {{ $preStop }} }
      {{- end }}
      resources:
        {{- toYaml .Values.resources | nindent 8 }}
      securityContext:
        {{- toYaml .Values.containerSecurityContext | nindent 8 }}
      volumeMounts:
        - { name: tmp, mountPath: /tmp }
        {{- range $i, $f := .Values.configFiles }}
        - { name: config-files, mountPath: {{ $f.path | quote }}, subPath: {{ printf "file-%d" $i | quote }}, readOnly: true }
        {{- end }}
        {{- if .Values.keyVault.enabled }}
        - { name: secrets-store, mountPath: {{ .Values.keyVault.mountPath }}, readOnly: true }
        {{- end }}
        {{- if .Values.workloadIdentity.tokenAudience }}
        - { name: client-assertion, mountPath: {{ trimSuffix "/" .Values.workloadIdentity.tokenPath }}, readOnly: true }
        {{- end }}
        {{- with .Values.extraVolumeMounts }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
  volumes:
    - { name: tmp, emptyDir: {} }
    {{- if .Values.configFiles }}
    - name: config-files
      configMap: { name: {{ printf "%s-files" (include "microservice.fullname" .) }} }
    {{- end }}
    {{- if .Values.keyVault.enabled }}
    - name: secrets-store
      csi:
        driver: secrets-store.csi.k8s.io
        readOnly: true
        volumeAttributes: { secretProviderClass: {{ include "microservice.fullname" . }} }
    {{- end }}
    {{- if .Values.workloadIdentity.tokenAudience }}
    # Audience = the Keycloak realm issuer: Keycloak only accepts an assertion issued for itself (IAM-02).
    - name: client-assertion
      projected:
        sources:
          - serviceAccountToken:
              audience: {{ .Values.workloadIdentity.tokenAudience | quote }}
              expirationSeconds: {{ int .Values.workloadIdentity.tokenExpirationSeconds }}
              path: client-assertion.jwt
    {{- end }}
    {{- with .Values.extraVolumes }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  {{- if and .Values.topologySpread.enabled (gt (int .Values.replicaCount) 1) }}
  topologySpreadConstraints:
    - maxSkew: {{ .Values.topologySpread.maxSkew }}
      topologyKey: topology.kubernetes.io/zone
      whenUnsatisfiable: ScheduleAnyway
      labelSelector:
        matchLabels:
          {{- include "microservice.selectorLabels" . | nindent 10 }}
  {{- end }}
  {{- with .Values.nodeSelector }}
  nodeSelector: {{ toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.tolerations }}
  tolerations: {{ toYaml . | nindent 4 }}
  {{- end }}
{{- end -}}
