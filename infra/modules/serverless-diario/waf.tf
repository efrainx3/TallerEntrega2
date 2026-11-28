# ------------------------------------------------------------------------------
# Protección ante abuso: AWS WAF delante de la etapa de API Gateway.
# Capas de limitación (de afuera hacia adentro):
#   1. WAF por IP            -> frena inundaciones y bots desde una dirección.
#   2. WAF por token         -> frena a un usuario autenticado que abusa (aunque cambie de IP).
#   3. Throttling de etapa   -> protege la capacidad total (api.tf).
#   4. Concurrencia reservada de cada Lambda -> techo duro de costo y de carga (funciones.tf).
# ------------------------------------------------------------------------------

resource "aws_wafv2_web_acl" "api" {
  name  = "${var.name}-diario-api"
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  # 1) Límite por IP. Holgado porque muchos móviles comparten IP tras el NAT del operador.
  rule {
    name     = "limite-por-ip"
    priority = 0

    action {
      block {
        custom_response {
          response_code = 429
        }
      }
    }

    statement {
      rate_based_statement {
        limit                 = var.waf_ip_limit_5min
        aggregate_key_type    = "IP"
        evaluation_window_sec = 300
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "limite-por-ip"
      sampled_requests_enabled   = true
    }
  }

  # 2) Límite por sesión: agrega por el valor de la cabecera Authorization (el token).
  rule {
    name     = "limite-por-token"
    priority = 1

    action {
      block {
        custom_response {
          response_code = 429
        }
      }
    }

    statement {
      rate_based_statement {
        limit                 = var.waf_token_limit_5min
        aggregate_key_type    = "CUSTOM_KEYS"
        evaluation_window_sec = 300

        custom_key {
          header {
            name = "authorization"
            text_transformation {
              priority = 0
              type     = "NONE"
            }
          }
        }
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "limite-por-token"
      sampled_requests_enabled   = true
    }
  }

  # 3) Reglas administradas por AWS: inyecciones, cuerpos anómalos, entradas maliciosas conocidas.
  rule {
    name     = "reglas-comunes-aws"
    priority = 2

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "reglas-comunes-aws"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "entradas-maliciosas-aws"
    priority = 3

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "entradas-maliciosas-aws"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${var.name}-diario-api"
    sampled_requests_enabled   = true
  }
}

resource "aws_wafv2_web_acl_association" "api" {
  resource_arn = aws_api_gateway_stage.diario.arn
  web_acl_arn  = aws_wafv2_web_acl.api.arn
}
