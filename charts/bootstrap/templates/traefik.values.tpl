{{- define "traefik.values" -}}
{{- with .Values.traefik }}
podDisruptionBudget:
  enabled: true
  minAvailable: 1
certificatesResolvers:
  letsencrypt:
    acme:
      email: "{{ .email }}"
      caServer: https://acme-v02.api.letsencrypt.org/directory # Production server
      #caServer: https://acme-staging-v02.api.letsencrypt.org/directory # Staging server
      dnsChallenge:
        provider: cloudflare
      storage: /data/acme.json
persistence:
  enabled: true
  name: data
  accessMode: ReadWriteMany
  storageClass: nfs-k8s
  size: 128Mi
  path: /data
deployment:
  revisionHistoryLimit: 2
  initContainers:
    - name: volume-permissions
      image: busybox:latest
      command: ["sh", "-c", "ls -la /; touch /data/acme.json; chmod -v 600 /data/acme.json"]
      volumeMounts:
      - mountPath: /data
        name: data
podSecurityContext: null
resources:
  requests:
    cpu: 50m
    memory: 100Mi
  limits:
    cpu: 500m
    memory: 250Mi
log:
  level: DEBUG
accessLog:
    enabled: true
ports:
  web:
    port: 80
    expose:
      tailscale: true
    http:
      redirections:
        entryPoint:
          to: websecure
          scheme: https
          permanent: true
    observability:
      accessLogs: false
      metrics: false
      tracing: false
  websecure:
    expose:
      tailscale: true
    http:
      tls:
        certResolver: letsencrypt
        domains:
        {{- range .domains }}
          - main: {{ .| quote }}
            sans:
            - "*.{{ .}}"
        {{- end }}
  postgres:
    expose:
      default: true
    port: 5432
    protocol: TCP
tlsOptions:
  default:
    minVersion: VersionTLS13
providers:
  file:
    enabled: true
    watch: true
    content:
      {{- .dynamic | toYaml | nindent 6 }}
  kubernetesGateway:
    enabled: false
  kubernetesIngress:
    publishedService:
      enabled: true
ingressRoute:
  {{- $clusterHostname := .clusterHostname }}
  {{- with .dashboard }}
  dashboard:
    enabled: {{ .enabled }}
    matchRule: (Host(`{{ .hostname }}`) || Host(`traefik.traefik.svc.cluster.local`)) && (PathPrefix(`/dashboard`) || PathPrefix(`/api`))
    entryPoints:
      - websecure
  {{- end }}
env:
  # work around trace setup error "error detecting resource: user: Current requires cgo or $USER set in environment"
  # See: https://github.com/traefik/traefik/issues/11992
  - name: USER
    value: "nobody"
  - name: HOST_IP
    valueFrom:
      fieldRef:
        fieldPath: status.hostIP
  - name: CF_API_EMAIL
    valueFrom:
      secretKeyRef:
        key: email
        name: cloudflare-api-credentials
  - name: CF_API_KEY
    valueFrom:
      secretKeyRef:
        key: apiKey
        name: cloudflare-api-credentials

service:
  annotations:
    metallb.io/loadBalancerIPs: {{ .loadBalancerIP }}
  additionalServices:
    tailscale:
      labels:
        traefik-service-label: tailscale
      annotations:
        tailscale.com/expose: "true"
        tailscale.com/proxy-group: "default"
      spec:
        type: LoadBalancer
        loadBalancerClass: tailscale
{{- end }}
{{- end -}}
