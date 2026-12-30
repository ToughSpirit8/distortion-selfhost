{{- define "distortion.name" -}}
{{- .Release.Name | trunc 40 | trimSuffix "-" -}}
{{- end -}}

{{- define "distortion.selector" -}}
app.kubernetes.io/name: distortion
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "distortion.labels" -}}
{{ include "distortion.selector" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/* What the schema cannot say. Included by the StatefulSet, so every render passes here. */}}
{{- define "distortion.check" -}}
{{- if not .Values.domain }}{{ fail "Set domain, e.g. --set domain=example.com: server N answers at s<N>.<domain>." }}{{ end -}}
{{- if and (not .Values.tls.secretName) (not .Values.tls.issuer) }}{{ fail "Set tls.secretName (a certificate for *.<domain>) or tls.issuer (a cert-manager ClusterIssuer)." }}{{ end -}}
{{- if and .Values.tls.secretName .Values.tls.issuer }}{{ fail "Set only one of tls.secretName and tls.issuer." }}{{ end -}}
{{- $last := add .Values.media.portBase (mul 3 .Values.replicas) -1 | int -}}
{{- if eq .Values.media.type "NodePort" -}}
{{- if or (lt (int .Values.media.portBase) 30000) (gt $last 32767) }}{{ fail (printf "The media ports %d-%d are outside the NodePort range 30000-32767: change media.portBase or replicas." (int .Values.media.portBase) $last) }}{{ end -}}
{{- else if gt $last 39999 }}{{ fail (printf "The media ports end at %d: they must stay under 40000, where the relay's own ports begin." $last) }}{{ end -}}
{{- end -}}

{{/* resources of a container: the chart's defaults under the values. (dict "root" $ "name" "external-integrations" "default" (dict ...)) */}}
{{- define "distortion.resources" -}}
{{- $own := get .root.Values.resources .name | default dict -}}
{{- toYaml (mergeOverwrite (deepCopy .default) (deepCopy $own)) -}}
{{- end -}}

{{- define "distortion.securityContext" -}}
allowPrivilegeEscalation: false
capabilities: {drop: [ALL]}
{{- end -}}

{{/* "true" when other servers may know this domain. distortion-p2p stops at the start when its own name is one that
     never names a public server (its rules: distortion-core ds-discovery origin.rs), so then it is not told it. */}}
{{- define "distortion.listable" -}}
{{- if not (or (regexMatch "\\.(alt|arpa|internal|invalid|local|localhost|onion|test)$" .Values.domain) (regexMatch "(^|\\.)xn--" .Values.domain)) }}true{{ end -}}
{{- end -}}

{{/* The gateway's settings, as name: value. extraEnv goes over them. */}}
{{- define "distortion.gatewayEnv" -}}
{{- $v := .Values }}
{{- $host := printf "s$(ORDINAL).%s" $v.domain }}
Storage__KeyFile: /app/secrets/db-key
LiveKit__Url: "wss://{{ $host }}"
LiveKit__ApiUrl: "http://127.0.0.1:7880"
LiveKit__TurnTtlSeconds: "300"
Voice__RoomsFile: data/rooms.json
Voice__TokenTtlMinutes: "30"
Voice__PresenceTtlSeconds: "45"
Voice__PresenceReconcileSeconds: "60"
Auth__UsersFile: data/users.json
Auth__SessionTokenKeyFile: /app/secrets/session-key.json
Auth__OpaqueSetupFile: /app/secrets/opaque-setup.json
Auth__ServerIdentityFile: /app/secrets/server-identity.json
Auth__PublicOrigins__0: "https://{{ $host }}"
# While the server has no owner, only the one-time invite in this file registers the first account.
Auth__OwnerClaimFile: /app/secrets/owner-claim
Auth__KeyholderClaimFile: /app/claims/keyholder-claim
Auth__SessionDays: "90"
Auth__SessionIdleDays: "30"
Auth__PasswordCheckDays: "14"
Auth__VapidSubject: "mailto:admin@{{ $v.domain }}"
Diagnostics__LogDirectory: data/logs
Diagnostics__MaxFileBytes: "20971520"
Diagnostics__RetainedFiles: "10"
Chat__RelayUrl: "ws://127.0.0.1:4000"
Chat__DatabaseFile: data/chat.sqlite
Chat__PublicOrigins__0: "https://{{ $host }}"
Chat__Keys: "true"
Chat__Refound: "true"
Chat__BlobMaxBytes: "20971536"
Chat__BlobUserQuotaBytes: "524288000"
Chat__BlobTotalQuotaBytes: "4294967296"
Chat__BlobMinFreeBytes: "268435456"
Discovery__Mode: relay
Discovery__ServiceUrl: "http://127.0.0.1:8090"
Discovery__ServiceStatusUrl: "http://127.0.0.1:8091/internal/status"
Discovery__InternalListen: "127.0.0.1:8083"
P2p__ServiceUrl: "http://127.0.0.1:8091"
Gifs__ServiceUrl: "http://127.0.0.1:8098"
{{- if $v.bufferGi }}
BufferedShare__ServiceUrl: "http://127.0.0.1:8097"
{{- end }}
{{- range $i, $cidr := $v.trustedProxies }}
Network__TrustedProxies__{{ $i }}: {{ $cidr | quote }}
{{- end }}
{{- end -}}
