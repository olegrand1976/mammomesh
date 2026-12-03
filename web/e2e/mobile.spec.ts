import { expect, test } from '@playwright/test'
import { ADMIN, connexion } from './aide'

// Écran de téléphone : aucune barre de défilement horizontale ; le menu est un tiroir.
test('suivi lisible sur téléphone @mobile', async ({ page }) => {
  await connexion(page, ADMIN.nouveau)
  await expect(page).toHaveURL(/\/suivi$/)
  const debordement = () => page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
  expect(await debordement()).toBeLessThanOrEqual(0)
  // Barre compacte en haut ; le menu reste fermé tant qu'on ne l'ouvre pas.
  expect((await page.locator('header.barre-mobile').boundingBox())!.height).toBeLessThan(60)
  // Lien du menu latéral (#barre-laterale) : l'accueil connecté a aussi ses propres liens « Campagnes ».
  const lienMenu = page.locator('#barre-laterale').getByRole('link', { name: 'Campagnes', exact: true })
  await expect(lienMenu).toBeHidden()
  await page.getByRole('button', { name: 'Menu' }).click()
  await lienMenu.click()
  await expect(page).toHaveURL(/\/suivi\/campagnes$/)
  await expect(page.getByRole('button', { name: 'Fermer le menu' })).toBeHidden()   // fermé après la navigation
  await page.getByRole('link', { name: 'Essai e2e', exact: true }).click()
  await expect(page.locator('canvas:not(details.guide canvas)').first()).toBeVisible()   // hors courbes d'exemple du guide replié
  expect(await debordement()).toBeLessThanOrEqual(0)
})
