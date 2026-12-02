# ADEIO — Livraison des corrections de validation et de génération

## Contenu et état

Les deux fichiers SQL de ce dossier sont des copies intégrales des fichiers de `supabase/migrations`. Le manifeste `SHA256SUMS.txt` permet de vérifier leur intégrité avec `Get-FileHash -Algorithm SHA256`. Les copies servent à la revue. Le répertoire de référence pour l’application reste `supabase/migrations`.

| Fichier du projet | Changement |
|---|---|
| `supabase/migrations/20261202000700_fix_contribution_due_period_ambiguity.sql` | Renomme les variables locales dans le RPC de génération manuelle. Conserve la signature, les validations, les calculs et la cible anti-doublon. Déjà présent dans le commit local `4bd62d4`. |
| `supabase/migrations/20261202000800_fix_member_due_trigger_period_ambiguity.sql` | Applique le même renommage à la fonction du trigger déclenché par la mise à jour d’une fiche. Conserve le trigger, les contrôles et les droits existants. |
| `src/app/admin/card-actions.ts` | Journalise le code et le message du RPC de validation. |
| `src/app/gestion-financiere/actions.ts` | Distingue le conflit d’échéance INR entre plans et les refus métier de l’aperçu, avec journalisation des erreurs. |
| `src/app/gestion-financiere/cotisations/page.tsx` et `src/components/contribution-generation-panel.tsx` | Affichent la première période historique verrouillée et distinguent l’année consultée du mandat de génération. Le lien 2027 dépend du référentiel des années actives. |
| `supabase/tests/verify_contribution_due_generation.sql` | Vérifie la première génération et une répétition sans doublon. |
| `supabase/tests/verify_member_review_and_cross_year_dues.sql` | Vérifie la validation explicite, les 36 lignes préexistantes, les échéances manquantes, la répétition et les périodes de janvier à août 2027. |

## Vérifications

TypeScript sans émission, ESLint ciblé, `git diff --check` et les 11 tests locaux existants ont réussi lors de la préparation. La comparaison statique des fonctions a confirmé que, après inversion des renommages, leurs corps correspondent à leurs versions de référence. Les tests existants ne démontrent pas une génération ni une validation réelle.

Les scripts SQL n’ont pas été exécutés. Ils nécessitent une base indépendante avec des comptes et des données synthétiques. Le test du mandat daté exige que ce mandat soit en cours au moment du test. Les deux scripts se terminent par `ROLLBACK`. Une restauration de sauvegarde n’a pas été réalisée pendant cette livraison.

## Ordre d’application

L’ordre des versions est **00700, puis 00800**. Le relevé en lecture seule de l’historique du projet de production `hykesxrkjxmnjmwypker` contient déjà **00700** et ne contient pas **00800**. Ce relevé établit l’enregistrement de la version, sans certifier à lui seul l’identité du SQL appliqué.

Avant toute intervention autorisée, vérifier la définition installée de 00700 en lecture seule et comparer les versions locales et distantes. Depuis le checkout retenu, confirmer que la CLI est liée au projet attendu, puis utiliser `supabase migration list --linked` et `supabase db push --linked --dry-run`. Sur la production, la seule version attendue est **00800**. Si la liste a changé ou propose une autre version, arrêter et expliquer l’écart. Après validation de la sauvegarde et autorisation, l’application se fait avec `supabase db push --linked`, puis l’historique et la définition installée sont de nouveau vérifiés. Les fichiers de ce dossier ne sont pas à appliquer séparément.

## Sauvegarde et preuve de restauration

1. Identifier le projet source, l’heure UTC de référence et le point de restauration disponible dans le tableau de bord Supabase. Consigner le type de sauvegarde, la date et sa rétention. Si le projet ne fournit pas de point utilisable, préparer un export selon le guide officiel Supabase et vérifier qu’il couvre PostgreSQL, le schéma Auth, les données Auth utiles et l’historique des migrations. Garder les accès et fichiers de sauvegarde hors Git, dans un emplacement chiffré à accès restreint.
2. Copier séparément les objets Storage. Une sauvegarde de base récupère les métadonnées de Storage, mais pas le contenu des fichiers. Conserver un inventaire par bucket et chemin avec tailles et sommes SHA-256 calculées sur les fichiers copiés. Inclure les photos, justificatifs et fichiers officiels nécessaires. Relever séparément les réglages de projet indispensables à la remise en service, dont les URL et modèles Auth, sans consigner leurs secrets dans le rapport.
3. Restaurer le point ou l’export sur une cible indépendante et autorisée, compatible avec le format de sauvegarde. Vérifier la référence de la cible avant de lancer la restauration. Désactiver les effets externes tels que les envois d’e-mails dans cet environnement. Restaurer aussi les objets Storage via le mécanisme prévu par le guide officiel et vérifier les références des fichiers.
4. Comparer avec l’inventaire établi au point de sauvegarde. Vérifier les comptages des plans, échéances, paiements et allocations, les totaux INR, les 36 échéances du plan concerné, l’UUID et le rôle du Super Admin, les fonctions, triggers et politiques utiles. Contrôler les nombres de fichiers, leurs sommes de contrôle et l’ouverture d’un échantillon de fichiers restaurés. Conserver le journal de restauration, les résultats des comparaisons et la date du contrôle. Une sauvegarde simplement visible dans le tableau de bord ne constitue pas une preuve de restauration réussie.
5. Si une restauration réelle devient nécessaire après la mise en production, faire autoriser explicitement le point de retour et mesurer l’écart avec les écritures intervenues depuis la sauvegarde. Une restauration complète au point antérieur peut effacer ces nouvelles écritures. La répétition de restauration se fait uniquement sur la cible indépendante.

Références officielles : [Sauvegardes Supabase](https://supabase.com/docs/guides/platform/backups), [Sauvegarde et restauration vers un autre projet](https://supabase.com/docs/guides/platform/migrating-within-supabase/backup-restore), [CLI et migrations](https://supabase.com/docs/reference/cli/supabase-db-push).
