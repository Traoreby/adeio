import type { Metadata } from "next";
import Link from "next/link";
import { ArrowDownToLine, ArrowLeft, FileText, LockKeyhole } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";

export const metadata: Metadata = { title: "Documents officiels · ADEIO" };

const publishedDate = new Intl.DateTimeFormat("fr-FR", {
  day: "2-digit",
  month: "long",
  year: "numeric",
  timeZone: "Asia/Kolkata",
});

export default async function OfficialDocumentsPage() {
  const { supabase, user } = await getSignedInUser();

  if (!supabase) {
    return <section className="member-space-page section-pad"><div className="container member-profile-container"><div className="member-space-empty"><h1>Documents officiels</h1><p>La bibliothèque est momentanément indisponible. Réessayez plus tard.</p></div></div></section>;
  }

  const { data: documents, error: documentsError } = await supabase
    .from("documents")
    .select("id,title,category,description,storage_path,published_at")
    .not("published_at", "is", null)
    .order("published_at", { ascending: false })
    .limit(100);

  const signedUrlByPath = new Map<string, string>();
  let signingFailed = false;
  if (!documentsError && documents?.length) {
    const { data: signedFiles, error: signingError } = await supabase
      .storage
      .from("official-documents")
      .createSignedUrls(documents.map((document) => document.storage_path), 600);

    signingFailed = Boolean(signingError);
    for (const file of signedFiles ?? []) {
      if (file.path && file.signedUrl && !file.error) signedUrlByPath.set(file.path, file.signedUrl);
    }
  }

  return <section className="member-space-page section-pad">
    <div className="container member-profile-container">
      <div className="member-space-heading">
        <div>
          <div className="eyebrow eyebrow-green">BIBLIOTHÈQUE ADEIO</div>
          <h1>Documents officiels</h1>
          <p>Retrouvez les documents publiés par l’association. Leur accès suit les règles de visibilité ADEIO.</p>
        </div>
        <FileText size={25} aria-hidden="true" />
      </div>

      <Link href={user ? "/espace-membre" : "/connexion?next=%2Fdocuments"} className="text-link">
        <ArrowLeft size={15} /> {user ? "Retour à mon espace" : "Connexion membre"}
      </Link>

      {documentsError ? <div className="member-space-empty" role="alert"><h2>Les documents n’ont pas pu être chargés</h2><p>Actualisez la page ou réessayez dans quelques instants.</p></div> : !documents?.length ? (
        <div className="member-space-empty"><h2>Aucun document publié</h2><p>Les statuts, procès-verbaux et autres documents officiels apparaîtront ici après leur publication.</p></div>
      ) : signingFailed ? (
        <div className="member-space-empty" role="alert"><h2>Les fichiers sont momentanément indisponibles</h2><p>Les documents sont bien répertoriés, mais leurs liens sécurisés n’ont pas pu être préparés. Réessayez dans quelques instants.</p></div>
      ) : (
        <div className="official-document-list">
          {documents.map((document) => {
            const signedUrl = signedUrlByPath.get(document.storage_path);
            return <article className="admin-card official-document-card" key={document.id}>
              <div className="official-document-icon"><FileText size={21} aria-hidden="true" /></div>
              <div className="official-document-copy">
                <span className="eyebrow eyebrow-green">{document.category}</span>
                <h2>{document.title}</h2>
                {document.description && <p>{document.description}</p>}
                {document.published_at && <small>Publié le {publishedDate.format(new Date(document.published_at))}</small>}
              </div>
              {signedUrl ? <a className="button-secondary official-document-link" href={signedUrl} target="_blank" rel="noreferrer">
                <ArrowDownToLine size={16} aria-hidden="true" /> Ouvrir le document
              </a> : <span className="official-document-unavailable"><LockKeyhole size={15} aria-hidden="true" /> Fichier indisponible</span>}
            </article>;
          })}
        </div>
      )}
      <p className="official-document-security"><LockKeyhole size={15} aria-hidden="true" /> Les fichiers restent dans un espace privé ; les liens d’accès expirent après 10 minutes.</p>
    </div>
  </section>;
}
