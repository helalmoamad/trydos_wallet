import 'kyc_analyze_id_response.dart';

/// Builds the `extracted` block of the KYC submit payload.
///
/// Pulled out of the bloc because this block is a contract, not a detail: the
/// backend validates it with `forbidNonWhitelisted`, so a single extra key
/// fails the whole submission with a 400 after the user has photographed
/// their ID and passed a paid liveness challenge.
///
/// [fallbackName] is used when the ID gave no name — the profile's own name,
/// already trimmed.
Map<String, String> buildSubmitExtracted({
  required KycExtractedData? extracted,
  required String fallbackName,
}) {
  final name = extracted?.name?.trim();

  // The same value goes in both number fields so `nationalIdNumber` is never
  // empty on the backend. First NON-EMPTY source, not first non-null: the OCR
  // returns an empty string as readily as nothing, and `??` would take it.
  final number = [extracted?.nationalNumber, extracted?.documentNumber]
      .map((value) => value?.trim() ?? '')
      .firstWhere((value) => value.isNotEmpty, orElse: () => '');

  return <String, String>{
    'idType': extracted?.idType ?? '',
    // The country travels by name only. `countryIso3` was sent here until
    // 2026-12-02 on the integration guide's instruction ("web forgets this —
    // send it when you have it"); the Worker forwards it as
    // `nationalityCountryIso3`, which the backend's DTO does not allow:
    //   400 [property nationalityCountryIso3 should not exist]
    // The backend resolves the country itself, and the only country-related
    // fields it keeps are `nationalityCountryId` and `nationalIdNumber`.
    'country': extracted?.country ?? '',
    'name': (name?.isNotEmpty ?? false) ? name! : fallbackName,
    'nationalNumber': number,
    'documentNumber': number,
    'birthday': extracted?.birthday ?? '',
    'expiryDate': extracted?.expiryDate ?? '',
  };
}
