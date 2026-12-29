<?php
// Affichage des erreurs (utile en développement)
ini_set('display_errors', 1);
ini_set('display_startup_errors', 1);
error_reporting(E_ALL);

$message = "Hello !";
?>
<!DOCTYPE html>
<html lang="fr">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Accueil & Configuration PHP</title>
    <style>
        body {
            font-family: system-ui, -apple-system, sans-serif;
            margin: 2rem;
            line-height: 1.5;
            color: #333;
        }
        h1 {
            color: #4F5D95;
            border-bottom: 2px solid #eee;
            padding-bottom: 0.5rem;
        }
    </style>
</head>
<body>

    <h1><?= htmlspecialchars($message) ?></h1>
    <p>Version de PHP actuelle : <strong><?= phpversion() ?></strong></p>

   

</body>
</html>