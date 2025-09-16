#!/bin/bash
# PMS Platform Deployment Script

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
NAMESPACE="${NAMESPACE:-pms-platform}"
RELEASE_NAME="${RELEASE_NAME:-pms}"
VALUES_FILE="${VALUES_FILE:-values-local.yaml}"
DEPLOYMENT_TYPE="${DEPLOYMENT_TYPE:-local}"

# Functions
log_info() {
    echo -e "${BLUE}ℹ️  $1${NC}"
}

log_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

log_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

log_error() {
    echo -e "${RED}❌ $1${NC}"
}

check_prerequisites() {
    log_info "Checking prerequisites..."

    # Check kubectl
    if ! command -v kubectl >/dev/null 2>&1; then
        log_error "kubectl is required but not installed. Please install kubectl."
        exit 1
    fi

    # Check helm
    if ! command -v ~/bin/helm >/dev/null 2>&1; then
        log_error "~/bin/helm is required but not installed. Please install helm."
        exit 1
    fi

    # Check cluster connectivity
    if ! kubectl cluster-info >/dev/null 2>&1; then
        log_error "Cannot connect to Kubernetes cluster. Please check your kubeconfig."
        exit 1
    fi

    log_success "All prerequisites met"
}

create_namespace() {
    log_info "Creating namespace: $NAMESPACE"

    if kubectl get namespace $NAMESPACE >/dev/null 2>&1; then
        log_warning "Namespace $NAMESPACE already exists"
    else
        kubectl create namespace $NAMESPACE
        log_success "Namespace $NAMESPACE created"
    fi
}

create_secrets() {
    log_info "Creating secrets..."

    # Check if secrets already exist
    if kubectl get secret pms-secrets -n $NAMESPACE >/dev/null 2>&1; then
        log_warning "Secrets already exist. Skipping secret creation."
        return
    fi

    # Set default values if not provided
    JWT_SECRET="${JWT_SECRET:-$(openssl rand -base64 32)}"

    if [ "$DEPLOYMENT_TYPE" = "local" ]; then
        DATABASE_URL="${DATABASE_URL:-postgresql://postgres:password@postgres.${NAMESPACE}.svc.cluster.local:5432/pms}"
        REDIS_URL="${REDIS_URL:-redis://redis.${NAMESPACE}.svc.cluster.local:6379}"
    else
        DATABASE_URL="${DATABASE_URL:-postgresql://username:password@your-db-host:5432/pms}"
        REDIS_URL="${REDIS_URL:-redis://your-redis-host:6379}"
    fi

    kubectl create secret generic pms-secrets \
        --from-literal=jwt-secret="$JWT_SECRET" \
        --from-literal=database-url="$DATABASE_URL" \
        --from-literal=redis-url="$REDIS_URL" \
        --from-literal=smtp-password="${SMTP_PASSWORD:-}" \
        -n $NAMESPACE

    log_success "Secrets created successfully"
}

deploy_dependencies() {
    if [ "$DEPLOYMENT_TYPE" = "local" ]; then
        log_info "Deploying local dependencies (PostgreSQL, Redis)..."

        # Add Bitnami repo
        ~/bin/helm repo add bitnami https://charts.bitnami.com/bitnami >/dev/null 2>&1 || true
        ~/bin/helm repo update >/dev/null 2>&1

        # Deploy PostgreSQL
        if ! ~/bin/helm list -n $NAMESPACE | grep -q postgres; then
            log_info "Deploying PostgreSQL..."
            ~/bin/helm install postgres bitnami/postgresql \
                --namespace $NAMESPACE \
                --set auth.postgresPassword=password \
                --set auth.database=pms \
                --set primary.persistence.size=10Gi \
                --wait --timeout=5m
            log_success "PostgreSQL deployed"
        else
            log_warning "PostgreSQL already deployed"
        fi

        # Deploy Redis
        if ! ~/bin/helm list -n $NAMESPACE | grep -q redis; then
            log_info "Deploying Redis..."
            ~/bin/helm install redis bitnami/redis \
                --namespace $NAMESPACE \
                --set auth.enabled=false \
                --set master.persistence.size=5Gi \
                --wait --timeout=5m
            log_success "Redis deployed"
        else
            log_warning "Redis already deployed"
        fi
    fi
}

deploy_pms_platform() {
    log_info "Deploying PMS Platform with Helm..."

    # Check if values file exists
    if [ ! -f "./helm/pms-chart/${VALUES_FILE}" ]; then
        log_error "Values file ./helm/pms-chart/${VALUES_FILE} not found"
        exit 1
    fi

    # Deploy/upgrade PMS platform
    ~/bin/helm upgrade --install $RELEASE_NAME ./helm/pms-chart \
        --namespace $NAMESPACE \
        --values ./helm/pms-chart/$VALUES_FILE \
        --set global.namespace=$NAMESPACE \
        --wait \
        --timeout=10m

    log_success "PMS Platform deployed successfully"
}

wait_for_pods() {
    log_info "Waiting for pods to be ready..."

    # Wait for all pods to be ready (timeout after 10 minutes)
    kubectl wait --for=condition=Ready pod -l app.kubernetes.io/name=pms -n $NAMESPACE --timeout=600s

    log_success "All pods are ready"
}

display_status() {
    echo ""
    log_info "Deployment Status:"
    echo ""

    # Show pod status
    echo "📦 Pods:"
    kubectl get pods -n $NAMESPACE -o wide

    echo ""
    echo "🌐 Services:"
    kubectl get services -n $NAMESPACE

    echo ""
    echo "🔗 Ingresses:"
    kubectl get ingress -n $NAMESPACE 2>/dev/null || echo "No ingresses found"
}

setup_port_forwarding() {
    if [ "$DEPLOYMENT_TYPE" = "local" ]; then
        log_info "Setting up port forwarding for local access..."

        # Create port forwarding script
        cat > /tmp/pms-port-forward.sh << 'EOF'
#!/bin/bash
NAMESPACE="pms-platform"

# Cleanup function
cleanup() {
    if [ -f /tmp/pms-port-forwards.pid ]; then
        echo "🧹 Cleaning up port forwards..."
        xargs kill < /tmp/pms-port-forwards.pid 2>/dev/null || true
        rm /tmp/pms-port-forwards.pid
    fi
}

# Setup cleanup on script exit
trap cleanup EXIT

# Function to start port forward
port_forward() {
    local service=$1
    local port=$2
    echo "🌐 Forwarding $service on port $port..."
    kubectl port-forward -n $NAMESPACE service/$service $port:$port &
    echo $! >> /tmp/pms-port-forwards.pid
}

echo "🚀 Starting port forwarding for PMS services..."

# Start port forwards
port_forward "api-gateway" 8080
port_forward "pms-admin" 3010
port_forward "pms-guest" 3011
port_forward "pms-staff" 3012
port_forward "pms-marketplace" 3013

echo ""
echo "✅ Port forwarding active! Access your applications:"
echo "   🎛️  Admin Dashboard: http://localhost:3010"
echo "   👥  Guest Portal: http://localhost:3011"
echo "   📱  Staff App: http://localhost:3012"
echo "   🏪  Marketplace: http://localhost:3013"
echo "   🌐  API Gateway: http://localhost:8080"
echo ""
echo "Press Ctrl+C to stop port forwarding"

# Keep script running
wait
EOF

        chmod +x /tmp/pms-port-forward.sh

        echo ""
        log_success "Port forwarding script created at /tmp/pms-port-forward.sh"
        log_info "Run the following command to start port forwarding:"
        echo "   bash /tmp/pms-port-forward.sh"
    fi
}

show_next_steps() {
    echo ""
    echo "🎉 Deployment completed successfully!"
    echo ""
    echo "📋 Next Steps:"
    echo "  1. Check all pods are running: kubectl get pods -n $NAMESPACE"
    echo "  2. View service logs: kubectl logs -l app=pms-backend -n $NAMESPACE"
    echo "  3. Access applications using port forwarding (for local deployment)"
    echo "  4. Configure monitoring: Deploy Prometheus/Grafana stack"
    echo "  5. Set up backup procedures for your databases"
    echo ""

    if [ "$DEPLOYMENT_TYPE" = "local" ]; then
        echo "🔧 Local Development Commands:"
        echo "  • Start port forwarding: bash /tmp/pms-port-forward.sh"
        echo "  • View all resources: kubectl get all -n $NAMESPACE"
        echo "  • Delete deployment: ~/bin/helm uninstall $RELEASE_NAME -n $NAMESPACE"
    fi

    echo ""
    echo "📖 For more information, see: https://github.com/charilaouc/pms-docs"
}

# Main execution
main() {
    echo ""
    echo "🚀 PMS Platform Deployment Script"
    echo "=================================="
    echo "Namespace: $NAMESPACE"
    echo "Release: $RELEASE_NAME"
    echo "Values: $VALUES_FILE"
    echo "Type: $DEPLOYMENT_TYPE"
    echo ""

    check_prerequisites
    create_namespace
    create_secrets
    deploy_dependencies
    deploy_pms_platform
    wait_for_pods
    display_status
    setup_port_forwarding
    show_next_steps
}

# Handle script arguments
case "${1:-}" in
    --help|-h)
        echo "PMS Platform Deployment Script"
        echo ""
        echo "Usage: $0 [OPTIONS]"
        echo ""
        echo "Options:"
        echo "  --help, -h          Show this help message"
        echo "  --local             Deploy for local development (default)"
        echo "  --production        Deploy for production"
        echo ""
        echo "Environment Variables:"
        echo "  NAMESPACE           Kubernetes namespace (default: pms-platform)"
        echo "  RELEASE_NAME        Helm release name (default: pms)"
        echo "  VALUES_FILE         Helm values file (default: values-local.yaml)"
        echo "  DEPLOYMENT_TYPE     Deployment type: local|production (default: local)"
        echo "  JWT_SECRET          JWT secret for authentication"
        echo "  DATABASE_URL        Database connection URL"
        echo "  REDIS_URL           Redis connection URL"
        echo ""
        echo "Examples:"
        echo "  $0 --local                          # Local deployment"
        echo "  $0 --production                     # Production deployment"
        echo "  NAMESPACE=staging $0                # Deploy to staging namespace"
        echo ""
        exit 0
        ;;
    --local)
        DEPLOYMENT_TYPE="local"
        VALUES_FILE="values-local.yaml"
        ;;
    --production)
        DEPLOYMENT_TYPE="production"
        VALUES_FILE="values-production.yaml"
        ;;
esac

# Run main function
main