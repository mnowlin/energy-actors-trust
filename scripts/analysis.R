#!/usr/bin/env Rscript

# Sourced by energy-actors-trust.qmd.
# Loads data and builds the tables/figures/objects referenced by the
# manuscript's code chunks and inline R.
#
# Pipeline:
#   1. Latent Class Analysis (LCA) of trust in 15 energy policy actors
#   2. Multinomial logit: demographics/political beliefs -> trust-class membership
#   3. Weighted regression: demographics/political beliefs/trust-class -> concern

library(dplyr)
library(tidyr)
library(ggplot2)
library(poLCA)
library(nnet)
library(estimatr)
library(modelsummary)

energy_actors_data <- read.csv("data/energyActorsDataWeighted.csv")

trust_vars <- grep("^trust\\.", names(energy_actors_data), value = TRUE)
concern_vars <- grep("^concern\\.", names(energy_actors_data), value = TRUE)

# ---------------------------------------------------------------------------
# 1. Latent Class Analysis
# ---------------------------------------------------------------------------

# Collapse the 0-10 trust items to a 3-level ordinal indicator (Low 0-3,
# Moderate 4-6, High 7-10) for LCA tractability; poLCA requires integer
# categories coded from 1.
recode_trust_3cat <- function(x) {
  as.integer(cut(x, breaks = c(-1, 3, 6, 10), labels = c(1, 2, 3)))
}

lca_data <- as.data.frame(lapply(energy_actors_data[trust_vars], recode_trust_3cat))

lca_formula <- as.formula(
  paste0("cbind(", paste(trust_vars, collapse = ", "), ") ~ 1")
)

# Class enumeration (k = 2-9) showed no BIC minimum, but the *rate* of BIC
# improvement drops sharply after k = 4 (elbow), entropy stays high (~0.85),
# and the 4-class solution is the smallest one where each class is
# qualitatively distinct rather than a further split of the same pattern.
# See literature/ for the model-comparison notes.
set.seed(20260101)
lca_fit <- poLCA(
  lca_formula,
  data = lca_data,
  nclass = 4,
  maxiter = 3000,
  nrep = 10,
  verbose = FALSE,
  na.rm = TRUE
)

# --- Label classes programmatically from their item-response profiles ------
# probhigh: rows = class, cols = trust item; cell = P(High trust | class)
probhigh <- sapply(lca_fit$probs, function(m) m[, 3])
colnames(probhigh) <- names(lca_fit$probs)

science_items <- c(
  "trust.nas", "trust.university.scientists",
  "trust.federal.scientists", "trust.state.scientists"
)
officials_items <- c("trust.state.officials", "trust.local.officials", "trust.utilities")

overall_trust <- rowMeans(probhigh)
science_gap <- rowMeans(probhigh[, science_items, drop = FALSE]) -
  rowMeans(probhigh[, officials_items, drop = FALSE])

class_rank <- order(overall_trust)
lowest_class <- class_rank[1]
highest_class <- class_rank[length(class_rank)]
middle_classes <- class_rank[-c(1, length(class_rank))]
science_class <- middle_classes[which.max(science_gap[middle_classes])]
generalized_class <- middle_classes[which.min(science_gap[middle_classes])]

class_labels <- character(nrow(probhigh))
class_labels[lowest_class] <- "Deep Distrust of All Actors"
class_labels[generalized_class] <- "Generalized Low Trust"
class_labels[science_class] <- "Trust in Scientists & Environmental Groups"
class_labels[highest_class] <- "Broad Institutional Trust"

# Order factor levels by class size (largest = reference category below)
class_size <- table(lca_fit$predclass)
level_order <- class_labels[order(-class_size)]

energy_actors_data$trust_class <- factor(
  class_labels[lca_fit$predclass],
  levels = level_order
)

# --- LCA summary objects for the manuscript ---------------------------------

lca_class_size_tbl <- energy_actors_data |>
  count(trust_class) |>
  mutate(pct = round(100 * n / sum(n), 1))

lca_entropy <- {
  p <- lca_fit$posterior
  p <- pmax(p, 1e-12)
  raw <- -sum(p * log(p))
  1 - raw / (nrow(p) * log(ncol(p)))
}

lca_profile_long <- as.data.frame(probhigh) |>
  mutate(class = class_labels) |>
  pivot_longer(-class, names_to = "item", values_to = "p_high") |>
  mutate(
    class = factor(class, levels = level_order),
    item = gsub("^trust\\.", "", item),
    item = gsub("\\.", " ", item)
  )

lca_profile_plot <- ggplot(lca_profile_long, aes(x = class, y = item, fill = p_high)) +
  geom_tile(color = "white") +
  scale_fill_gradient(low = "white", high = "steelblue4", limits = c(0, 1),
                       name = "P(High\nTrust)") +
  labs(x = NULL, y = NULL) +
  theme_minimal(base_size = 10) +
  theme(axis.text.x = element_text(angle = 30, hjust = 1))

# ---------------------------------------------------------------------------
# 2. Demographics/political beliefs -> trust-class membership
# ---------------------------------------------------------------------------

energy_actors_data$trust_class <- relevel(energy_actors_data$trust_class,
                                           ref = level_order[1])

# Display-only factor (class name + class size, e.g. "Broad Institutional
# Trust (26.5%)") used solely for tbl-mnl's column headers, matching the
# Table 2 layout in Wehde & Nowlin (2023). trust_class itself (no % suffix)
# remains the version used everywhere else (e.g. the concern-regression rows).
class_pct <- setNames(round(100 * as.numeric(class_size) / sum(class_size), 1),
                       class_labels)
level_order_pct <- paste0(level_order, " (", class_pct[level_order], "%)")
energy_actors_data$trust_class_pct <- factor(
  paste0(as.character(energy_actors_data$trust_class), " (",
         class_pct[as.character(energy_actors_data$trust_class)], "%)"),
  levels = level_order_pct
)

# trump.approval: 1-5, higher = more approval of Trump (confirmed by author)
mnl_fit <- multinom(
  trust_class_pct ~ age + male + white + college + inc +
    democrat + republican + trump.approval,
  data = energy_actors_data,
  weights = weight,
  trace = FALSE
)

# ---------------------------------------------------------------------------
# 2b. Party composition of each trust class
#     Weighted percent of Democrats and of Republicans falling in each class
#     (each party's column sums to 100). Differences are tested class by
#     class with a weighted linear probability model (class indicator ~
#     Republican) among partisans, HC1 robust SEs. Independents excluded.
# ---------------------------------------------------------------------------

partisans <- energy_actors_data |> filter(democrat == 1 | republican == 1)

party_class_tbl <- bind_rows(lapply(level_order, function(cl) {
  y <- as.numeric(partisans$trust_class == cl)
  fit <- lm_robust(y ~ republican, data = partisans, weights = weight,
                   se_type = "HC1")
  dem_pct <- 100 * weighted.mean(y[partisans$democrat == 1],
                                 partisans$weight[partisans$democrat == 1])
  rep_pct <- 100 * weighted.mean(y[partisans$republican == 1],
                                 partisans$weight[partisans$republican == 1])
  data.frame(class = cl, dem_pct = dem_pct, rep_pct = rep_pct,
             diff = rep_pct - dem_pct,
             p = unname(fit$p.value["republican"]))
}))

party_class_display <- party_class_tbl |>
  mutate(stars = case_when(p < 0.001 ~ "***", p < 0.01 ~ "**",
                           p < 0.05 ~ "*", p < 0.1 ~ "†", TRUE ~ ""),
         dem_pct = sprintf("%.1f", dem_pct),
         rep_pct = sprintf("%.1f", rep_pct),
         diff = paste0(sprintf("%.1f", diff), stars)) |>
  dplyr::select(class, dem_pct, rep_pct, diff)

party_n <- c(dem = sum(partisans$democrat == 1), rep = sum(partisans$republican == 1))

# ---------------------------------------------------------------------------
# 3. Validity check: does trust-class membership predict concern about
#    pollution, net of demographics and political beliefs? A single flagship
#    outcome (rather than all five concern items) to keep this a validity
#    check on the LCA typology, not a second full study.
# ---------------------------------------------------------------------------

concern_fit <- lm_robust(
  concern.pollution ~ age + male + white + college + inc +
    democrat + republican + trump.approval + trust_class,
  data = energy_actors_data,
  weights = weight,
  se_type = "HC1"
)

# ---------------------------------------------------------------------------
# 4. Objects for inline R in the manuscript text
# ---------------------------------------------------------------------------

# Format a p-value APA-style without the leading zero (e.g., ".055")
fmt_p <- function(p) sub("^0", "", sprintf("%.3f", p))
# Format a number to a fixed number of decimals
fmt_n <- function(x, digits = 2) sprintf(paste0("%.", digits, "f"), x)

# Class sizes (%) and P(High trust) by class, indexed by class label
class_pct_inline <- setNames(lca_class_size_tbl$pct,
                             as.character(lca_class_size_tbl$trust_class))
prob_high_inline <- probhigh
rownames(prob_high_inline) <- class_labels

# Multinomial logit coefficients and Wald p-values, rows = class label
mnl_summary <- summary(mnl_fit)
mnl_coef_inline <- mnl_summary$coefficients
mnl_p_inline <- 2 * pnorm(-abs(mnl_summary$coefficients / mnl_summary$standard.errors))
rownames(mnl_coef_inline) <- sub(" \\([0-9.]+%\\)$", "", rownames(mnl_coef_inline))
rownames(mnl_p_inline) <- rownames(mnl_coef_inline)

# Concern regression coefficients and p-values
concern_coef_inline <- coef(concern_fit)
concern_p_inline <- concern_fit$p.value

# Party composition by class, indexed by class label (cols: dem_pct, rep_pct, diff, p)
party_pct_inline <- as.matrix(party_class_tbl[, c("dem_pct", "rep_pct", "diff", "p")])
rownames(party_pct_inline) <- party_class_tbl$class

# Caption for tbl-mnl, with the reference class's size computed
mnl_caption <- paste0(
  "Multinomial logit coefficient estimates predicting trust-class membership ",
  "(reference class: ", level_order[1], ", ", class_pct_inline[level_order[1]],
  "%). Standard errors are in parentheses."
)
